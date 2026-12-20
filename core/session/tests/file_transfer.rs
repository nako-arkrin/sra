use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use sra_platform_api::{FileAction, MockPlatform};
use sra_protocol::{AppId, AppLaunch, AppList, Body, FileTransfer, FileTransferAction, WindowId};
use sra_security::{AppAccessPolicy, Identity, PeerPolicy};
use sra_session::{Approval, Client, Host, MAX_FILE_SIZE, Trust};

fn approve() -> Approval {
    Arc::new(|_| Box::pin(async { true }))
}

#[tokio::test]
async fn file_associations_open_with_app_drop_on_window_and_policy() -> Result<()> {
    let platform = Arc::new(MockPlatform::default());
    platform.set_wallpaper_preview(vec![125; 32 * 20 * 4]);
    platform.add_app_with_types(
        "editor",
        "Text Editor",
        &["txt", "md"],
        &["public.plain-text"],
    );
    platform.add_app_with_types("secret", "Private App", &["txt"], &["public.plain-text"]);

    let host_id = Identity::generate();
    let client_id = Identity::generate();
    let host_trust = Trust::default();
    let client_trust = Trust::default();
    let host = Arc::new(Host::new(host_id.clone(), host_trust, platform.clone()));

    let mut allowed = std::collections::BTreeSet::new();
    allowed.insert("editor".to_string());
    host.set_policy(
        client_id.id(),
        PeerPolicy {
            apps: AppAccessPolicy::Selected(allowed.clone()),
            allow_existing_windows: false,
            clipboard: false,
            files: false,
        },
    );

    let server = sra_transport::listen(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)), &host_id)?;
    let addr = server.local_addr()?;
    let host_task = tokio::spawn({
        let host = host.clone();
        async move {
            if let Some(incoming) = server.accept().await
                && let Ok(conn) = incoming.await
            {
                let _ = host.serve(conn, approve()).await;
            }
        }
    });

    let endpoint = sra_transport::client(SocketAddr::from((Ipv4Addr::LOCALHOST, 0)))?;
    let mut client = Client::connect(
        &endpoint,
        addr,
        host_id.id(),
        &client_id,
        &client_trust,
        Arc::new(|_, _| {}),
        None,
    )
    .await?;

    // Drain initial permission messages and verify FilePermission(false).
    let mut initial_file_perm = None;
    for _ in 0..4 {
        let msg =
            tokio::time::timeout(Duration::from_secs(2), client.channels.control.rx.receive())
                .await??;
        if let Body::FilePermission(perm) = msg {
            initial_file_perm = Some(perm.allowed);
            break;
        }
    }
    assert_eq!(initial_file_perm, Some(false));

    // AppList includes file associations and respects AppAccessPolicy.
    client
        .channels
        .control
        .tx
        .send(Body::AppList(AppList::default()))
        .await?;
    let list = loop {
        match client.channels.control.rx.receive().await? {
            Body::AppList(list) if list.response => break list,
            _ => {}
        }
    };
    assert_eq!(list.wallpaper_rgba, vec![125; 32 * 20 * 4]);
    assert_eq!(list.apps.len(), 1);
    assert_eq!(list.apps[0].app.as_ref().unwrap().value, "editor");
    assert_eq!(list.apps[0].file_extensions, vec!["txt", "md"]);
    assert_eq!(list.apps[0].content_types, vec!["public.plain-text"]);

    // Transfer rejected while PeerPolicy.files is false.
    client
        .channels
        .file
        .tx
        .send(Body::FileTransfer(FileTransfer {
            name: "blocked.txt".into(),
            offset: 0,
            data: b"nope".to_vec(),
            complete: true,
            transfer_id: 1,
            total_size: 4,
            app: Some(AppId {
                value: "editor".into(),
            }),
            window: None,
            drop_x: None,
            drop_y: None,
            action: FileTransferAction::OpenWithApp as i32,
        }))
        .await?;
    let denied = loop {
        if let Body::FileTransferResult(res) = client.channels.control.rx.receive().await? {
            break res;
        }
    };
    assert_eq!(denied.transfer_id, 1);
    assert!(!denied.ok);
    assert_eq!(denied.error, "file_sharing_disabled");

    // Enable file sharing for this peer; Host pushes FilePermission(true).
    host.set_policy(
        client_id.id(),
        PeerPolicy {
            apps: AppAccessPolicy::Selected(allowed),
            allow_existing_windows: false,
            clipboard: false,
            files: true,
        },
    );
    let enabled_perm = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if let Body::FilePermission(perm) = client.channels.control.rx.receive().await? {
                return Ok::<_, anyhow::Error>(perm.allowed);
            }
        }
    })
    .await??;
    assert!(enabled_perm);

    // Chunked OpenWithApp transfer succeeds.
    client
        .channels
        .file
        .tx
        .send(Body::FileTransfer(FileTransfer {
            name: "notes.md".into(),
            offset: 0,
            data: b"# Hello ".to_vec(),
            complete: false,
            transfer_id: 2,
            total_size: 13,
            app: Some(AppId {
                value: "editor".into(),
            }),
            window: None,
            drop_x: None,
            drop_y: None,
            action: FileTransferAction::OpenWithApp as i32,
        }))
        .await?;
    client
        .channels
        .file
        .tx
        .send(Body::FileTransfer(FileTransfer {
            name: "notes.md".into(),
            offset: 8,
            data: b"World".to_vec(),
            complete: true,
            transfer_id: 2,
            total_size: 13,
            app: Some(AppId {
                value: "editor".into(),
            }),
            window: None,
            drop_x: None,
            drop_y: None,
            action: FileTransferAction::OpenWithApp as i32,
        }))
        .await?;

    let mut created_window = None;
    let open_result = loop {
        match client.channels.control.rx.receive().await? {
            Body::WindowCreate(win) => created_window = win.window.map(|w| w.value),
            Body::FileTransferResult(res) if res.transfer_id == 2 => break res,
            _ => {}
        }
    };
    assert!(open_result.ok, "unexpected error: {}", open_result.error);
    assert!(open_result.instance.is_some());

    // Ensure a window exists for DropOnWindow test.
    let window_id = match created_window {
        Some(id) => id,
        None => {
            client
                .channels
                .control
                .tx
                .send(Body::AppLaunch(AppLaunch {
                    app: Some(AppId {
                        value: "editor".into(),
                    }),
                }))
                .await?;
            loop {
                if let Body::WindowCreate(win) = client.channels.control.rx.receive().await? {
                    break win.window.unwrap().value;
                }
            }
        }
    };

    // DropOnWindow onto the active window succeeds.
    client
        .channels
        .file
        .tx
        .send(Body::FileTransfer(FileTransfer {
            name: "dropped.txt".into(),
            offset: 0,
            data: b"drop payload".to_vec(),
            complete: true,
            transfer_id: 3,
            total_size: 12,
            app: None,
            window: Some(WindowId { value: window_id }),
            drop_x: Some(0.25),
            drop_y: Some(0.75),
            action: FileTransferAction::DropOnWindow as i32,
        }))
        .await?;
    let drop_result = loop {
        if let Body::FileTransferResult(res) = client.channels.control.rx.receive().await?
            && res.transfer_id == 3
        {
            break res;
        }
    };
    assert!(drop_result.ok, "unexpected error: {}", drop_result.error);

    let opened = platform.opened_files();
    assert_eq!(opened.len(), 2);
    assert_eq!(opened[0].action, FileAction::OpenWithApp);
    assert_eq!(opened[0].name, "notes.md");
    assert_eq!(std::fs::read(&opened[0].path)?, b"# Hello World");
    assert_eq!(opened[1].action, FileAction::DropOnWindow);
    assert_eq!(opened[1].window, Some(window_id));
    assert_eq!(opened[1].drop_x, Some(0.25));
    assert_eq!(opened[1].drop_y, Some(0.75));
    assert_eq!(std::fs::read(&opened[1].path)?, b"drop payload");

    // Unshared app, unknown window, traversal filename, and oversized file are all rejected.
    let bad_transfers = [
        (
            4,
            FileTransfer {
                name: "x.txt".into(),
                offset: 0,
                data: b"a".to_vec(),
                complete: true,
                transfer_id: 4,
                total_size: 1,
                app: Some(AppId {
                    value: "secret".into(),
                }),
                window: None,
                drop_x: None,
                drop_y: None,
                action: FileTransferAction::OpenWithApp as i32,
            },
            "application is not shared",
        ),
        (
            5,
            FileTransfer {
                name: "x.txt".into(),
                offset: 0,
                data: b"a".to_vec(),
                complete: true,
                transfer_id: 5,
                total_size: 1,
                app: None,
                window: Some(WindowId { value: 999_999 }),
                drop_x: Some(0.5),
                drop_y: Some(0.5),
                action: FileTransferAction::DropOnWindow as i32,
            },
            "target_window_unavailable",
        ),
        (
            6,
            FileTransfer {
                name: "../escape.txt".into(),
                offset: 0,
                data: b"a".to_vec(),
                complete: true,
                transfer_id: 6,
                total_size: 1,
                app: Some(AppId {
                    value: "editor".into(),
                }),
                window: None,
                drop_x: None,
                drop_y: None,
                action: FileTransferAction::OpenWithApp as i32,
            },
            "invalid_filename",
        ),
        (
            7,
            FileTransfer {
                name: "huge.bin".into(),
                offset: 0,
                data: vec![],
                complete: false,
                transfer_id: 7,
                total_size: MAX_FILE_SIZE + 1,
                app: Some(AppId {
                    value: "editor".into(),
                }),
                window: None,
                drop_x: None,
                drop_y: None,
                action: FileTransferAction::OpenWithApp as i32,
            },
            "file_too_large",
        ),
    ];

    for (id, transfer, expected_error) in bad_transfers {
        client
            .channels
            .file
            .tx
            .send(Body::FileTransfer(transfer))
            .await?;
        let res = loop {
            if let Body::FileTransferResult(res) = client.channels.control.rx.receive().await?
                && res.transfer_id == id
            {
                break res;
            }
        };
        assert!(!res.ok);
        assert_eq!(res.error, expected_error);
    }

    for item in opened {
        let _ = std::fs::remove_file(item.path);
    }
    client.close();
    let _ = host_task.await;
    Ok(())
}
