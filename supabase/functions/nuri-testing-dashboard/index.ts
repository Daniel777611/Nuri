import { createGateway } from "./gateway.mjs";
import { expectedDigest } from "./deployment_config.ts";

Deno.serve(createGateway({
  expectedDigest,
  projectUrl: Deno.env.get("SUPABASE_URL") ?? "",
  serviceKey: Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "",
}));
