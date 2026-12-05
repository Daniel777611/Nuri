# NURI dashboard testing data

Deploy this function in `Nuri-Testing`. The function reads through that project's built-in service credential and accepts only authorized `GET` and `HEAD` requests for the dashboard's permitted tables and columns.

Include `deployment_config.ts` with the SHA-256 digest of a random 32-byte token represented as 64 lowercase hexadecimal characters. Keep the token itself in the `NURI_ADMIN_TESTING_READ_TOKEN` Vercel Production Secret. The function validates the token directly. Set `verify_jwt` to `false` for this function. Set the user and testing Supabase project URLs on the Vercel dashboard host using the names in `.env.example`.

After deployment, call `/api/internal/admin-dashboard/readiness` with `X-Nuri-Testing-Read-Token`. A successful response confirms a read against both bindings without returning account data. The dashboard always requires its existing administrator authentication.
