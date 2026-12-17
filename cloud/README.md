# Murmur Cloud

Murmur's optional free plan, paid for with the credits from the Sarvam Startup Program. Someone who signs in with
their email gets dictation (Sarvam's speech-to-text) and commands (Sarvam 105B) through this Worker, up to ₹150 of
Sarvam usage a month, with no model to download and no key of their own.

Murmur works without it: everything on this computer, with no sign-in, stays the default in the Mac and Windows apps.

## What it sees and keeps

- It passes on what the app would otherwise send straight to Sarvam: audio to transcribe, and a command with the
  screen text needed to carry it out. It stores none of it.
- The database (`schema.sql`) holds accounts (email), devices (a random id per install), sign-in codes (hashed),
  and usage counts in paise. Nothing anyone said or wrote.
- The apps never send files, the search index, memory or meetings to it. Meeting notes and the memory reader can't
  pick Murmur Cloud at all (`RouterChoice.forPrivateWork` on the Mac, `Provider::allowed_for_private_work` on
  Windows), and a command on Murmur Cloud gets no memory, profile or learned rules (and self-improvement doesn't
  run on it). When a command searches files, the matches are shown in Murmur's own window instead of being sent to
  the model.

## Limits

Set in `wrangler.toml` under `[vars]`:

| Setting | Default | What it does |
| --- | --- | --- |
| `ALLOWANCE_PAISE` | `15000` | ₹150 per account per month (renews on the 1st, India time) |
| `DAILY_CAP_PAISE` | `300000` | ₹3,000 a day for everyone together, so the credits can't drain in a day |
| `MAX_DEVICES` | `3` | Devices per account |
| `ACCOUNTS_PER_DEVICE_A_MONTH` | `2` | New accounts one device can sign in to in a month |
| `ALLOWED_MODELS` | `sarvam-105b,…` | The only chat models it passes on |
| `MAX_OUTPUT_TOKENS` | `4096` | The largest reply a command can ask for |

Emails are normalised before counting (Gmail dots and `+tags` fold into one account) and throwaway-mail domains are
refused. The `PAISE_PER_*` prices are Sarvam's pay-as-you-go rates as of December 2026; if the programme gives you
lower rates, lower them so the allowance stretches further.

## Setting it up

You need the Cloudflare account that will run it, the Sarvam API key the programme credits are on, and a Resend
account for the sign-in emails. Secrets are typed in when wrangler asks for them; none go in any file.

1. **Install and sign in to Cloudflare.**

   ```sh
   cd cloud
   npm install
   npx wrangler login
   ```

2. **Create the database** and copy the `database_id` it prints into `wrangler.toml` (replace
   `PUT-THE-ID-FROM-wrangler-d1-create-HERE`).

   ```sh
   npx wrangler d1 create murmur-cloud
   npm run db:init
   ```

3. **Set up sign-in emails.** In Resend, add the domain `usemurmur.live` (Domains → Add; region: Tokyo or Mumbai if
   offered, the closest to most users) and add the DNS records it shows (the DKIM `resend._domainkey` TXT, the `send`
   MX and SPF TXT, and the DMARC TXT it suggests) where usemurmur.live's DNS is managed: today that is Hostinger
   (hPanel → Domains → usemurmur.live → DNS / Nameservers), or Cloudflare after step 6's move. Wait until Resend
   shows the domain as **Verified**: until then every email fails (the app says "Couldn't send the email"). Then
   create an API key with **Sending access** for that domain only. The sender is `EMAIL_FROM` in `wrangler.toml`.

4. **Enter the secrets.** Each command asks you to paste the value.

   ```sh
   npx wrangler secret put SARVAM_API_KEY     # the key with the programme credits
   npx wrangler secret put RESEND_API_KEY
   npx wrangler secret put TOKEN_SECRET       # any long random text, e.g. from: openssl rand -base64 48
   ```

   Changing `TOKEN_SECRET` later signs everyone out.

5. **Deploy.**

   ```sh
   npm test
   npm run deploy
   ```

   It prints a `https://murmur-cloud.<your-subdomain>.workers.dev` address. Opening it should show
   `{"name":"Murmur Cloud","ok":true}`.

6. **Give it its address.** The apps look for `https://cloud.usemurmur.live`. A Worker's custom domain needs the
   domain's DNS on Cloudflare; usemurmur.live's is at Hostinger today (a CNAME from there to workers.dev does not
   work). Either:
   - **Move the DNS to Cloudflare (recommended, free):** Cloudflare → Add a domain → usemurmur.live (Free plan). It
     copies the existing records; check the website's (Netlify) and Resend's are there. Then in Hostinger set the
     domain's nameservers to the two Cloudflare gives. Once it's active: Workers & Pages → murmur-cloud → Settings →
     Domains & Routes → Add → Custom domain → `cloud.usemurmur.live`.
   - **Or keep Hostinger:** use the `murmur-cloud.<you>.workers.dev` address, and change the default in the apps
     (`MurmurCloud.base` in `Sources/AgentKit/MurmurCloud.swift`, `base()` in `shell/src-tauri/src/ai/cloud.rs`)
     before the release.

7. **Try it.** In the Mac app, Settings → Murmur Cloud (or on Windows, Settings → Murmur Cloud (optional)): sign in with
   your email, then choose Murmur Cloud as the model. Dictate a sentence and run a command, then check the allowance
   bar moved.

## How the keys are kept

- **Where they live:** `SARVAM_API_KEY`, `RESEND_API_KEY` and `TOKEN_SECRET` are Worker secrets (`wrangler secret
  put`). Cloudflare keeps them encrypted, hands them only to this Worker while it runs, and never shows them again,
  in the dashboard or the API. They are in no file in this repository, no app, no log and no reply: the apps only
  ever get their own sign-in token. For local runs they go in `.dev.vars`, which git ignores.
- **What each can do:** the Sarvam key reaches only Sarvam (the Worker adds it to requests it passes on). The Resend
  key should have sending access only, for usemurmur.live only. `TOKEN_SECRET` signs the apps' tokens and keys the
  stored sign-in codes, so the database alone (a backup, a leak) gives neither tokens nor codes.
- **What's stored:** emails, random device ids, usage counts in paise, and sign-in codes as keyed hashes for ten
  minutes. No audio, no text, nothing anyone said. Rate-limit counts are hashed and deleted after two days (the
  daily clean-up, `[triggers]` in `wrangler.toml`).
- **Signing out and deleting:** signing out removes the device on the server, so its token stops working at once.
  Deleting the account removes the email and signs out every device; only that month's spending stays, under a keyed
  hash, so deleting and signing up again doesn't bring a fresh allowance.
- **Rotating:** `npx wrangler secret put <NAME>` with a new value replaces it at once. A new `TOKEN_SECRET` signs
  everyone out; a new Sarvam or Resend key changes nothing for users. Revoke the old one in Sarvam's or Resend's
  dashboard after. Rotate straight away if a key may have been seen.
- **Who can change them:** anyone with access to the Cloudflare account. Use two-factor sign-in there, and on Sarvam
  and Resend. Never set `DEV` on the real Worker (it returns sign-in codes in the reply).

## Testing without email or credits

```sh
npm test                      # the Worker against a local SQLite, with Sarvam faked
```

For a server the apps can talk to without Resend, deploy a second Worker with `DEV = "1"` in its `[vars]`: the sign-in
code then comes back in the reply instead of by email. Never set `DEV` on the real one.

The whole way through from the Windows app's own code, against a local copy (`npx wrangler dev --local --var DEV:1
--var ALLOWANCE_PAISE:40 --var SARVAM_BASE:http://127.0.0.1:<a Sarvam stand-in>`, with `SARVAM_API_KEY` and
`TOKEN_SECRET` in a `.dev.vars` file that stays out of git):

```sh
MURMUR_CLOUD_URL=http://127.0.0.1:8787 cargo test --bin murmur-shell cloud_end_to_end -- --ignored
```

It signs in, checks a wrong code is refused, sends a command (whole and streamed) and a dictation, checks meetings
can't use Murmur Cloud, runs the allowance out and reads Murmur Cloud's message, then signs out. Point the Mac app at it with
`defaults write com.copico.Murmur murmurCloudURL https://…` and Windows with the `MURMUR_CLOUD_URL` environment variable.

## Watching spend

```sh
npx wrangler d1 execute murmur-cloud --remote --command \
  "SELECT day, paise / 100.0 AS rupees FROM daily ORDER BY day DESC LIMIT 14"
npx wrangler d1 execute murmur-cloud --remote --command \
  "SELECT COUNT(*) AS accounts, SUM(paise) / 100.0 AS rupees FROM usage WHERE month = strftime('%Y-%m', 'now')"
```

Sarvam's dashboard shows the credits left. If spend runs ahead of them, lower `ALLOWANCE_PAISE` or `DAILY_CAP_PAISE`
and deploy again: the new limits apply at once.
