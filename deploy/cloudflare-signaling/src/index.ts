import { DurableObject } from "cloudflare:workers";

export interface Env {
  HOST_ROOMS: DurableObjectNamespace<HostSignalingRoom>;
  SIGNALING_TOKEN?: string;
}

interface SocketAttachment {
  role: "host" | "client";
  deviceId: string;
  sessionId?: string;
}

interface HostMetaRow {
  [key: string]: SqlStorageValue;
  host_name: string;
  direct_ipv6_json: string;
  updated_at_ms: number;
}

interface DirectoryHostRow {
  [key: string]: SqlStorageValue;
  host_id: string;
  host_name: string;
  updated_at_ms: number;
}

export interface HostPresenceStatus {
  online: boolean;
  host_id: string;
  short_code: string;
  name: string;
  direct: string[];
  ipv6: string[];
  updated_at_ms: number;
}

const DIRECTORY_ROOM_NAME = "__directory__";
const DIRECTORY_STALE_MS = 48 * 60 * 60 * 1000;

const MAX_CLOCK_SKEW_MS = 5 * 60 * 1000;
const MAX_WS_MESSAGE_BYTES = 8192;
const MAX_CANDIDATES = 8;
const ROOM_IDLE_CLEANUP_MS = 24 * 60 * 60 * 1000;

const CORS_HEADERS: Record<string, string> = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "GET, OPTIONS",
  "access-control-allow-headers":
    "authorization, content-type, x-sra-pubkey, x-sra-timestamp, x-sra-signature",
};

function jsonResponse(body: unknown, status = 200): Response {
  return Response.json(body, { status, headers: CORS_HEADERS });
}

function isHex(value: string, expectedLength: number): boolean {
  return (
    value.length === expectedLength && /^[0-9a-f]+$/.test(value)
  );
}

function hexToBytes(hex: string): Uint8Array | null {
  const clean = hex.trim().toLowerCase();
  if (clean.length === 0 || clean.length % 2 !== 0 || !/^[0-9a-f]+$/.test(clean)) {
    return null;
  }
  const bytes = new Uint8Array(clean.length / 2);
  for (let i = 0; i < bytes.length; i++) {
    bytes[i] = parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

function bytesToHex(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

async function constantTimeTokenMatches(
  provided: string,
  expected: string
): Promise<boolean> {
  const encoder = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(provided)),
    crypto.subtle.digest("SHA-256", encoder.encode(expected)),
  ]);
  return crypto.subtle.timingSafeEqual(a, b);
}

async function verifyBearerToken(request: Request, env: Env): Promise<boolean> {
  const expected = (env.SIGNALING_TOKEN ?? "").trim();
  if (!expected) return true;
  const header = request.headers.get("authorization") ?? "";
  if (!header.toLowerCase().startsWith("bearer ")) return false;
  const provided = header.slice(7).trim();
  if (!provided) return false;
  return constantTimeTokenMatches(provided, expected);
}

async function verifySignedIdentity(
  request: Request,
  role: "host" | "client",
  targetHostId: string
): Promise<string | null> {
  const pubkeyHex = (request.headers.get("x-sra-pubkey") ?? "").trim().toLowerCase();
  const timestampRaw = (request.headers.get("x-sra-timestamp") ?? "").trim();
  const sigHex = (request.headers.get("x-sra-signature") ?? "").trim().toLowerCase();
  if (!isHex(pubkeyHex, 64) || !isHex(sigHex, 128) || !/^[0-9]{10,16}$/.test(timestampRaw)) {
    return null;
  }
  const timestampMs = Number(timestampRaw);
  if (!Number.isFinite(timestampMs) || Math.abs(Date.now() - timestampMs) > MAX_CLOCK_SKEW_MS) {
    return null;
  }
  const pubkeyBytes = hexToBytes(pubkeyHex);
  const sigBytes = hexToBytes(sigHex);
  if (!pubkeyBytes || !sigBytes) return null;

  const digest = await crypto.subtle.digest("SHA-256", pubkeyBytes);
  const derivedDeviceId = bytesToHex(new Uint8Array(digest));
  if (role === "host" && derivedDeviceId !== targetHostId) {
    return null;
  }

  try {
    const key = await crypto.subtle.importKey(
      "raw",
      pubkeyBytes,
      { name: "Ed25519" },
      false,
      ["verify"]
    );
    const payload = new TextEncoder().encode(
      `sra-signal-v1|${role}|${targetHostId}|${timestampRaw}`
    );
    const ok = await crypto.subtle.verify({ name: "Ed25519" }, key, sigBytes, payload);
    return ok ? derivedDeviceId : null;
  } catch {
    return null;
  }
}

function sanitizeEndpoints(list: unknown): string[] {
  if (!Array.isArray(list)) return [];
  const out: string[] = [];
  for (const item of list) {
    if (typeof item !== "string") continue;
    const trimmed = item.trim();
    if (trimmed.length >= 3 && trimmed.length <= 96 && !trimmed.includes(" ")) {
      out.push(trimmed);
      if (out.length >= MAX_CANDIDATES) break;
    }
  }
  return out;
}

function mergeSanitizedEndpoints(...lists: unknown[]): string[] {
  const out: string[] = [];
  for (const list of lists) {
    for (const item of sanitizeEndpoints(list)) {
      if (!out.includes(item)) {
        out.push(item);
        if (out.length >= MAX_CANDIDATES) return out;
      }
    }
  }
  return out;
}

export class HostSignalingRoom extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.blockConcurrencyWhile(async () => {
      this.ctx.storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS host_meta (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          host_name TEXT NOT NULL DEFAULT '',
          direct_ipv6_json TEXT NOT NULL DEFAULT '[]',
          updated_at_ms INTEGER NOT NULL DEFAULT 0
        )
      `);
      this.ctx.storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS directory_hosts (
          host_id TEXT PRIMARY KEY,
          host_name TEXT NOT NULL DEFAULT '',
          updated_at_ms INTEGER NOT NULL DEFAULT 0
        )
      `);
    });
    // Respond to keepalive pings at the edge without waking the hibernated Durable Object.
    this.ctx.setWebSocketAutoResponse(
      new WebSocketRequestResponsePair('{"type":"ping"}', '{"type":"pong"}')
    );
  }

  async getStatus(hostId: string): Promise<HostPresenceStatus> {
    const hosts = this.ctx.getWebSockets("host");
    const rows = this.ctx.storage.sql
      .exec<HostMetaRow>("SELECT host_name, direct_ipv6_json, updated_at_ms FROM host_meta WHERE id = 1")
      .toArray();
    const row = rows[0];
    let ipv6: string[] = [];
    if (row) {
      try {
        ipv6 = sanitizeEndpoints(JSON.parse(row.direct_ipv6_json));
      } catch {
        ipv6 = [];
      }
    }
    return {
      online: hosts.length > 0,
      host_id: hostId,
      short_code: hostId.slice(0, 8).toUpperCase(),
      name: row?.host_name ?? "",
      direct: hosts.length > 0 ? ipv6 : [],
      ipv6: hosts.length > 0 ? ipv6 : [],
      updated_at_ms: row?.updated_at_ms ?? 0,
    };
  }

  async registerDirectoryHost(hostId: string, name: string): Promise<void> {
    if (!isHex(hostId, 64)) return;
    const now = Date.now();
    this.ctx.storage.sql.exec(
      `INSERT INTO directory_hosts (host_id, host_name, updated_at_ms)
       VALUES (?, ?, ?)
       ON CONFLICT(host_id) DO UPDATE SET
         host_name = excluded.host_name,
         updated_at_ms = excluded.updated_at_ms`,
      hostId,
      name.slice(0, 128),
      now
    );
    this.ctx.storage.sql.exec(
      "DELETE FROM directory_hosts WHERE updated_at_ms < ?",
      now - DIRECTORY_STALE_MS
    );
  }

  async unregisterDirectoryHost(hostId: string): Promise<void> {
    if (!isHex(hostId, 64)) return;
    this.ctx.storage.sql.exec("DELETE FROM directory_hosts WHERE host_id = ?", hostId);
  }

  async listDirectoryHostIds(): Promise<string[]> {
    const cutoff = Date.now() - DIRECTORY_STALE_MS;
    this.ctx.storage.sql.exec("DELETE FROM directory_hosts WHERE updated_at_ms < ?", cutoff);
    const rows = this.ctx.storage.sql
      .exec<DirectoryHostRow>(
        "SELECT host_id, host_name, updated_at_ms FROM directory_hosts ORDER BY updated_at_ms DESC LIMIT 32"
      )
      .toArray();
    return rows.map((row) => row.host_id).filter((id) => isHex(id, 64));
  }

  override async fetch(request: Request): Promise<Response> {
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
      return jsonResponse({ error: "websocket_upgrade_required" }, 426);
    }
    const role = request.headers.get("x-sra-verified-role");
    const deviceId = request.headers.get("x-sra-verified-device");
    const hostId = request.headers.get("x-sra-target-host") ?? "";
    if ((role !== "host" && role !== "client") || !deviceId || !hostId) {
      return jsonResponse({ error: "unauthorized" }, 401);
    }

    const pair = new WebSocketPair();
    const [clientSocket, serverSocket] = Object.values(pair);

    if (role === "host") {
      for (const old of this.ctx.getWebSockets("host")) {
        try {
          old.close(1012, "replaced by newer host session");
        } catch {
          // Ignore already-closed sockets
        }
      }
      const attachment: SocketAttachment = { role: "host", deviceId };
      this.ctx.acceptWebSocket(serverSocket, ["host"]);
      serverSocket.serializeAttachment(attachment);
      await this.ctx.storage.setAlarm(Date.now() + ROOM_IDLE_CLEANUP_MS);
      console.log(JSON.stringify({ event: "host_connected", host_id: hostId }));
    } else {
      if (this.ctx.getWebSockets("host").length === 0) {
        return jsonResponse({ error: "host_offline" }, 404);
      }
      const sessionId = crypto.randomUUID();
      const attachment: SocketAttachment = {
        role: "client",
        deviceId,
        sessionId,
      };
      this.ctx.acceptWebSocket(serverSocket, ["client", `session:${sessionId}`]);
      serverSocket.serializeAttachment(attachment);
    }

    return new Response(null, { status: 101, webSocket: clientSocket });
  }

  override async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const text =
      typeof message === "string"
        ? message
        : new TextDecoder().decode(message);
    if (text.length > MAX_WS_MESSAGE_BYTES) {
      ws.close(1009, "message too large");
      return;
    }

    const attachment = ws.deserializeAttachment() as SocketAttachment | null;
    if (!attachment) {
      ws.close(1008, "missing attachment");
      return;
    }

    let payload: Record<string, unknown>;
    try {
      payload = JSON.parse(text) as Record<string, unknown>;
    } catch {
      ws.close(1003, "invalid json");
      return;
    }

    const type = payload.type;
    if (attachment.role === "host") {
      if (type === "announce") {
        const name =
          typeof payload.name === "string" ? payload.name.trim().slice(0, 128) : "";
        const directEndpoints = mergeSanitizedEndpoints(payload.direct, payload.ipv6);
        this.ctx.storage.sql.exec(
          `INSERT INTO host_meta (id, host_name, direct_ipv6_json, updated_at_ms)
           VALUES (1, ?, ?, ?)
           ON CONFLICT(id) DO UPDATE SET
             host_name = excluded.host_name,
             direct_ipv6_json = excluded.direct_ipv6_json,
             updated_at_ms = excluded.updated_at_ms`,
          name,
          JSON.stringify(directEndpoints),
          Date.now()
        );
        ws.send(JSON.stringify({ type: "announced" }));
        try {
          await this.env.HOST_ROOMS.getByName(DIRECTORY_ROOM_NAME).registerDirectoryHost(
            attachment.deviceId,
            name
          );
        } catch {
          // Directory indexing is best-effort
        }
      } else if (type === "punch_answer") {
        const sessionId =
          typeof payload.session_id === "string" ? payload.session_id : "";
        const token = typeof payload.token === "string" ? payload.token : "";
        if (!sessionId || !isHex(token, 32)) return;
        const candidates = sanitizeEndpoints(payload.candidates);
        const directEndpoints = mergeSanitizedEndpoints(payload.direct, payload.ipv6);
        const targets = this.ctx.getWebSockets(`session:${sessionId}`);
        const messageOut = JSON.stringify({
          type: "punch_answer",
          session_id: sessionId,
          token,
          candidates,
          direct: directEndpoints,
          ipv6: directEndpoints,
        });
        for (const clientWs of targets) {
          try {
            clientWs.send(messageOut);
          } catch {
            // Client already disconnected
          }
        }
      }
    } else if (attachment.role === "client") {
      if (type === "offer" && attachment.sessionId) {
        const hosts = this.ctx.getWebSockets("host");
        if (hosts.length === 0) {
          ws.send(JSON.stringify({ type: "error", reason: "host_offline" }));
          ws.close(1000, "host offline");
          return;
        }
        const candidates = sanitizeEndpoints(payload.candidates);
        const tokenBytes = new Uint8Array(16);
        crypto.getRandomValues(tokenBytes);
        const token = bytesToHex(tokenBytes);
        const rows = this.ctx.storage.sql
          .exec<HostMetaRow>("SELECT direct_ipv6_json FROM host_meta WHERE id = 1")
          .toArray();
        let hostIPv6: string[] = [];
        if (rows[0]) {
          try {
            hostIPv6 = sanitizeEndpoints(JSON.parse(rows[0].direct_ipv6_json));
          } catch {
            hostIPv6 = [];
          }
        }
        ws.send(
          JSON.stringify({
            type: "offer_ack",
            session_id: attachment.sessionId,
            token,
            direct: hostIPv6,
            ipv6: hostIPv6,
          })
        );
        const punchRequest = JSON.stringify({
          type: "punch_request",
          session_id: attachment.sessionId,
          client_id: attachment.deviceId,
          token,
          candidates,
        });
        for (const hostWs of hosts) {
          try {
            hostWs.send(punchRequest);
          } catch {
            // Ignore stale socket
          }
        }
      }
    }
  }

  override async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    const attachment = ws.deserializeAttachment() as SocketAttachment | null;
    try {
      ws.close(code, reason);
    } catch {
      // Already closed
    }
    if (attachment?.role === "host" && this.ctx.getWebSockets("host").length === 0) {
      try {
        await this.env.HOST_ROOMS.getByName(DIRECTORY_ROOM_NAME).unregisterDirectoryHost(
          attachment.deviceId
        );
      } catch {
        // Ignore directory cleanup errors
      }
    }
  }

  override async webSocketError(ws: WebSocket): Promise<void> {
    const attachment = ws.deserializeAttachment() as SocketAttachment | null;
    try {
      ws.close(1011, "websocket error");
    } catch {
      // Ignore
    }
    if (attachment?.role === "host" && this.ctx.getWebSockets("host").length === 0) {
      try {
        await this.env.HOST_ROOMS.getByName(DIRECTORY_ROOM_NAME).unregisterDirectoryHost(
          attachment.deviceId
        );
      } catch {
        // Ignore directory cleanup errors
      }
    }
  }

  override async alarm(): Promise<void> {
    if (this.ctx.getWebSockets("host").length === 0) {
      this.ctx.storage.sql.exec("DELETE FROM host_meta");
    } else {
      await this.ctx.storage.setAlarm(Date.now() + ROOM_IDLE_CLEANUP_MS);
    }
  }
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return jsonResponse({
        status: "ok",
        service: "sra-cloudflare-signaling",
      });
    }

    if (!(await verifyBearerToken(request, env))) {
      return jsonResponse({ error: "unauthorized" }, 401);
    }

    if (url.pathname === "/v1/hosts" && request.method === "GET") {
      const verifiedClient = await verifySignedIdentity(request, "client", "directory");
      if (!verifiedClient) {
        return jsonResponse({ error: "invalid_signature" }, 401);
      }
      const directoryStub = env.HOST_ROOMS.getByName(DIRECTORY_ROOM_NAME);
      const hostIds = await directoryStub.listDirectoryHostIds();
      const statuses = await Promise.all(
        hostIds.map(async (hostId) => {
          try {
            return await env.HOST_ROOMS.getByName(hostId).getStatus(hostId);
          } catch {
            return null;
          }
        })
      );
      const onlineHosts: HostPresenceStatus[] = [];
      for (const status of statuses) {
        if (!status) continue;
        if (status.online) {
          onlineHosts.push(status);
        } else {
          ctx.waitUntil(directoryStub.unregisterDirectoryHost(status.host_id));
        }
      }
      return jsonResponse({ hosts: onlineHosts });
    }

    const presenceMatch = /^\/v1\/presence\/([0-9a-f]{64})$/.exec(url.pathname);
    if (presenceMatch && request.method === "GET") {
      const hostId = presenceMatch[1];
      const stub = env.HOST_ROOMS.getByName(hostId);
      const status = await stub.getStatus(hostId);
      return jsonResponse(status);
    }

    const wsMatch = /^\/v1\/(host|client)\/([0-9a-f]{64})$/.exec(url.pathname);
    if (wsMatch && request.method === "GET") {
      const role = wsMatch[1] as "host" | "client";
      const hostId = wsMatch[2];
      const verifiedDevice = await verifySignedIdentity(request, role, hostId);
      if (!verifiedDevice) {
        return jsonResponse({ error: "invalid_signature" }, 401);
      }
      const headers = new Headers(request.headers);
      headers.set("x-sra-verified-role", role);
      headers.set("x-sra-verified-device", verifiedDevice);
      headers.set("x-sra-target-host", hostId);
      const stub = env.HOST_ROOMS.getByName(hostId);
      return stub.fetch(new Request(request.url, { method: "GET", headers }));
    }

    return jsonResponse({ error: "not_found" }, 404);
  },
} satisfies ExportedHandler<Env>;
