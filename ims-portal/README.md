# IMS - Inventory Management System

Website on **Vercel**, logins and data in **Supabase**, code in **GitHub**.

## Set it up (about six steps)

### 1. Supabase: create the database
1. On supabase.com, create a project. Choose the Mumbai region if it is offered, and save the database password.
2. Open **SQL Editor**, paste everything in `supabase/migrations/20261225100000_ims.sql`, and click **Run**. Run it once only. Then do the same with `20261228170000_bulk_upload.sql`.
3. Add yourself as the first admin. Change the name and email, then run:

```sql
insert into ims.staff (name, email, role) values ('Your name', 'you@yourcompany.com', 'adm');
```

Use small letters for the email. Everyone else is added later from the **Users** page.

### 2. GitHub: upload the code
1. Create a new **private** repository, for example `ims-portal`.
2. Click **uploading an existing file** and drag in everything inside this folder. Do not upload `node_modules` or `.env` files.

### 3. Vercel: put it online
1. **Add New > Project**, then import the GitHub repository. Leave the build settings as they are.
2. Add two environment variables. Both values are in Supabase, under the project's API settings:
   - `SUPABASE_URL` - the project address, such as `https://abcd.supabase.co`
   - `SUPABASE_PUBLISHABLE_KEY` - the key that starts with `sb_publishable_`
3. Click **Deploy**. Never use the `sb_secret_` key here. The build stops if you do.

After this, each change pushed to GitHub's main branch goes live by itself.

### 4. Supabase: staff login by email
1. **Authentication > URL Configuration**: set **Site URL** to your Vercel address.
2. **Authentication > Emails**: connect your own SMTP. Until you do, Supabase only emails members of your Supabase project team, a few times an hour.
3. In both the **Magic Link** and **Confirm signup** templates, include the code: `Your IMS code is {{ .Token }}`
4. Keep **Confirm email** switched on. IMS trusts confirmed addresses, so switching it off would weaken login.

### 4b. Staff login with Google (recommended)
1. In Google Cloud Console, create an OAuth client of type **Web application**. For company-only use, set the consent screen audience to **Internal**.
2. Authorized redirect URI: `https://YOUR-PROJECT.supabase.co/auth/v1/callback`
3. In Supabase, **Authentication > Sign In / Providers > Google**: enable it and paste the Client ID and Client Secret. The secret goes only here.
4. **Authentication > URL Configuration**: Site URL and Redirect URLs must include your Vercel address.

Only emails on the IMS **Users** page get in. Anyone else sees a message to ask the admin.

### 5. Supabase: vendor login by mobile
1. **Authentication > Sign In / Providers > Phone**: enable it and connect an SMS provider. SMS in India needs DLT registration.
2. For testing without SMS, add test numbers there with a fixed code, such as `919876500001=123456`. Placeholder provider details are enough for test numbers. Remove them before going live.
3. Keep phone confirmation switched on.

### 6. Fill in your data
Log in as admin. Add staff under **Users**. Then add projects, vendors, centers and the warehouse location under **Lists**, and items with opening stock under **Stock**.

## Delivery codes until SMS is connected
Codes for vendors and center superintendents appear on the admin's **Messages** page, with an **Open in WhatsApp** button. The admin sends them by hand. This means an admin can see delivery codes. Vendors also see their own code after logging in.

## Bulk upload
**Bulk upload** is in the top bar for the admin, SCM team and warehouse. Download the template, fill it and upload it. The database checks every row first and saves all or nothing. Up to 500 entries at a time. Steps that need a one-time code cannot be uploaded.

## Who can do what
Rules are checked inside the database, so changing the web page does not get around them.

| | Admin | SCM | Warehouse | Field team | Vendor |
|---|---|---|---|---|---|
| Users | Yes | | | | |
| Lists and stock changes | Yes | Yes | | | |
| Raise or cancel requests | | Yes | | | |
| Dispatch, assign rider, count returns | | | Yes | | |
| Pick up, location, hand over with code | | | | Own jobs | |
| Mark ready for pick up | | | | | Own material |
| See data | All | All | All | Own jobs | Own material |

Every change is saved in `ims.log` with the person, role and time. Codes are not logged.

## For developers
- `src/` is the website, plain HTML, CSS and JavaScript. `npm run build` writes `dist/`.
- `npm test` runs the database tests. Set `TEST_DATABASE_URL` to an **empty** Postgres database, never the live one.
- For a later database change, add a new file in `supabase/migrations/`. Do not edit the first one once it has been run.
- Pages refresh every 15 seconds. Each load sends all movements to staff, so plan an archive once there are several thousand.
- Useful report: `select * from ims.lines` gives one row per item line.
