import { createClient, type SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.116.0";

const BUCKET = "bh-receipts";
const PAGE_SIZE = 1000;
const REMOVE_BATCH_SIZE = 500;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const RECEIPT_RE = /^[0-9a-f]{64}\.jpg$/;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

type StorageItem = { name: string; id: string | null; metadata?: unknown };

function json(status: number, payload: Record<string, unknown>) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function messageOf(error: unknown): string {
  if (error instanceof Error) return error.message.slice(0, 900);
  return String(error).slice(0, 900);
}

async function listAll(
  admin: SupabaseClient,
  path: string,
  renewLease: () => Promise<void>,
): Promise<StorageItem[]> {
  const result: StorageItem[] = [];
  for (let offset = 0; ; offset += PAGE_SIZE) {
    await renewLease();
    const { data, error } = await admin.storage.from(BUCKET).list(path, {
      limit: PAGE_SIZE,
      offset,
      sortBy: { column: "name", order: "asc" },
    });
    if (error) throw new Error(`Receipt listing failed: ${error.message}`);
    const page = (data ?? []) as StorageItem[];
    result.push(...page);
    if (page.length < PAGE_SIZE) break;
  }
  return result;
}

async function listHouseholdReceiptPaths(
  admin: SupabaseClient,
  houseId: string,
  renewLease: () => Promise<void>,
): Promise<string[]> {
  const rootItems = await listAll(admin, houseId, renewLease);
  const paths: string[] = [];

  for (const folder of rootItems) {
    if (folder.id !== null) {
      throw new Error(`Unexpected object directly under household receipt folder: ${folder.name}`);
    }
    if (!UUID_RE.test(folder.name)) {
      throw new Error(`Unexpected receipt owner folder: ${folder.name}`);
    }

    const userPath = `${houseId}/${folder.name}`;
    const files = await listAll(admin, userPath, renewLease);
    for (const file of files) {
      if (file.id === null || !RECEIPT_RE.test(file.name)) {
        throw new Error(`Unexpected receipt object; refusing unsafe cleanup: ${userPath}/${file.name}`);
      }
      paths.push(`${userPath}/${file.name}`);
    }
  }
  return paths;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json(405, { ok: false, error: "POST required" });

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const readNamedKey = (pluralName: string, singularName: string, legacyName: string) => {
    const dictionary = Deno.env.get(pluralName);
    if (dictionary) {
      try {
        const keys = JSON.parse(dictionary) as Record<string, string>;
        if (typeof keys.default === "string" && keys.default) return keys.default;
      } catch {
        throw new Error(`${pluralName} must contain a JSON key dictionary with a default entry`);
      }
    }
    return Deno.env.get(singularName) ?? Deno.env.get(legacyName);
  };
  const anonKey = readNamedKey("SUPABASE_PUBLISHABLE_KEYS", "SUPABASE_PUBLISHABLE_KEY", "SUPABASE_ANON_KEY");
  const adminKey = readNamedKey("SUPABASE_SECRET_KEYS", "SUPABASE_SECRET_KEY", "SUPABASE_SERVICE_ROLE_KEY");
  const authorization = req.headers.get("Authorization");
  if (!supabaseUrl || !anonKey || !adminKey) {
    return json(500, { ok: false, error: "Edge Function environment is incomplete" });
  }
  if (!authorization?.startsWith("Bearer ")) {
    return json(401, { ok: false, error: "Sign in required" });
  }

  const accessToken = authorization.slice("Bearer ".length).trim();
  const caller = createClient(supabaseUrl, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: authorization } },
  });
  const { data: userData, error: userError } = await caller.auth.getUser(accessToken);
  if (userError || !userData.user) return json(401, { ok: false, error: "Invalid or expired session" });

  let body: { houseId?: unknown; confirmName?: unknown };
  try { body = await req.json(); } catch { return json(400, { ok: false, error: "Invalid JSON body" }); }
  const houseId = typeof body.houseId === "string" ? body.houseId.toLowerCase() : "";
  const confirmName = typeof body.confirmName === "string" ? body.confirmName : "";
  if (!UUID_RE.test(houseId) || !confirmName || confirmName.length > 512) {
    return json(400, { ok: false, error: "Invalid household id or confirmation name" });
  }

  // A retry after a lost HTTP response must report the already-completed deletion.
  const { data: prior, error: statusError } = await caller.rpc("bh_house_deletion_status", {
    p_house_id: houseId,
  });
  if (statusError) return json(500, { ok: false, error: `Could not check deletion status: ${statusError.message}` });
  if (prior?.status === "completed") {
    return json(200, {
      ok: true,
      alreadyCompleted: true,
      houseId,
      jobId: prior.jobId,
      deletedReceiptFiles: prior.receiptFileCount ?? 0,
    });
  }

  // Removing a versioned object's current path may create a delete marker and
  // leave historical receipt bytes recoverable. Fail closed unless versioning
  // is DISABLED (the default for buckets that have never enabled versioning).
  // New-format Supabase secret API keys (sb_secret_...) belong only in the
  // apikey header. supabase-js also adds an Authorization fallback for normal
  // PostgREST/Storage requests, so strip that fallback for this admin client.
  // Legacy service_role JWT keys keep their normal Bearer header behavior.
  const adminFetch: typeof fetch = adminKey.startsWith("sb_secret_")
    ? async (input, init) => {
        const headers = new Headers(init?.headers);
        headers.delete("Authorization");
        return fetch(input, { ...init, headers });
      }
    : fetch;

  const admin = createClient(supabaseUrl, adminKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { fetch: adminFetch },
  });
  const { data: bucketInfo, error: bucketInfoError } = await admin.storage.getBucket(BUCKET);
  if (bucketInfoError || !bucketInfo) {
    return json(503, {
      ok: false,
      error: `Could not verify receipt bucket configuration: ${bucketInfoError?.message ?? "bucket not found"}`,
      retryable: false,
    });
  }
  const versioningStatus = (bucketInfo as { versioning_status?: string | null }).versioning_status;
  if (versioningStatus !== "DISABLED") {
    return json(409, {
      ok: false,
      error: `Permanent deletion is blocked because ${BUCKET} object versioning is ${versioningStatus ?? "UNKNOWN"}. This cleanup supports only DISABLED versioning; SUSPENDED may still retain older versions.`,
      retryable: false,
    });
  }

  const { data: jobId, error: beginError } = await caller.rpc("bh_begin_house_deletion", {
    p_house_id: houseId,
    p_confirm_name: confirmName,
  });
  if (beginError || typeof jobId !== "string" || !UUID_RE.test(jobId)) {
    const msg = beginError?.message ?? "Could not start deletion job";
    return json(/already in progress/i.test(msg) ? 409 : 403, { ok: false, error: msg, retryable: true });
  }

  const { data: workerToken, error: claimError } = await caller.rpc("bh_claim_house_deletion", {
    p_house_id: houseId,
    p_job_id: jobId,
  });
  if (claimError || typeof workerToken !== "string" || !UUID_RE.test(workerToken)) {
    return json(409, {
      ok: false,
      error: claimError?.message ?? "Deletion job is already claimed",
      retryable: true,
      jobId,
    });
  }

  const renewLease = async () => {
    const { error } = await admin.rpc("bh_extend_house_deletion_lease", {
      p_job_id: jobId,
      p_worker_token: workerToken,
    });
    if (error) throw new Error(`Deletion worker lease renewal failed: ${error.message}`);
  };

  try {
    let paths = await listHouseholdReceiptPaths(admin, houseId, renewLease);
    let deletedCount = 0;
    for (let i = 0; i < paths.length; i += REMOVE_BATCH_SIZE) {
      await renewLease();
      const batch = paths.slice(i, i + REMOVE_BATCH_SIZE);
      const { error } = await admin.storage.from(BUCKET).remove(batch);
      if (error) throw new Error(`Receipt removal failed: ${error.message}`);
      deletedCount += batch.length;
    }

    paths = await listHouseholdReceiptPaths(admin, houseId, renewLease);
    if (paths.length !== 0) throw new Error(`${paths.length} receipt file(s) remain after cleanup`);

    await renewLease();
    const { error: completeError } = await admin.rpc("bh_mark_house_deletion_storage_complete", {
      p_house_id: houseId,
      p_job_id: jobId,
      p_receipt_count: deletedCount,
      p_worker_token: workerToken,
    });
    if (completeError) throw new Error(`Could not record storage completion: ${completeError.message}`);

    const { error: finalizeError } = await admin.rpc("bh_finalize_house_deletion", {
      p_house_id: houseId,
      p_job_id: jobId,
      p_worker_token: workerToken,
    });
    if (finalizeError) throw new Error(`Database finalization failed: ${finalizeError.message}`);

    return json(200, { ok: true, houseId, jobId, deletedReceiptFiles: deletedCount });
  } catch (error) {
    const failure = messageOf(error);
    try {
      const { error: markFailureError } = await admin.rpc("bh_mark_house_deletion_failed", {
        p_job_id: jobId,
        p_worker_token: workerToken,
        p_error: failure,
      });
      if (markFailureError) console.error("Could not mark deletion job failed", markFailureError.message);
    } catch (markFailureError) {
      console.error("Could not mark deletion job failed", messageOf(markFailureError));
    }
    console.error("delete-household failed", { houseId, jobId, error: failure });
    return json(500, { ok: false, error: failure, retryable: true, jobId });
  }
});
