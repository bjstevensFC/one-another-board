# "One Another" Board

A public community bulletin board for prayer requests, needs, and trades for hire.

- **Anyone** can read the board.
- People **sign in with an email and password** (or an emailed sign-in link) to post, pray along, report a post, or see contact details. Passwords need 8+ characters with letters and numbers; "Forgot password?" emails a reset link.
- **New accounts need the church code.** Moderators see and change it at the top of the Review tab. Existing accounts are never asked for it. (Set up by `supabase/updates/2026-11-13-church-code.sql` plus the "Before User Created" hook in Supabase → Authentication → Auth Hooks.)
- **Moderators approve** every new post before it appears, and see reported posts in a Review tab.
- Posts **expire after 60 days**. Authors can renew them, mark them answered or met, or remove them.
- **Needs and Freecycle posts can come down sooner.** The author can pick a date within the next 60 days, and the post shows "Open until …" or "Available until …" on the board. (See `supabase/updates/2026-11-19-removal-date.sql`.)
- **Prayer topics.** Prayer requests can be tagged with topics (Urgent, Health & healing, Family & relationships, Work & finances, Grief & loss, Guidance & decisions, Faith & spiritual growth, Praise & thanksgiving). Tags show on the card, Urgent in red, and the Prayer requests tab has a topic filter. (See `supabase/updates/2026-12-09-prayer-tags.sql`.)
- **Answered prayers stay up.** When someone marks a prayer request answered, it stays on the board in green (until it expires) instead of disappearing, and moderators get an email. (See `supabase/updates/2026-12-09-answered-prayer-alerts.sql`.)
- **Emails to posters.** Posters get an email when a moderator approves or declines their post (moderators can add a reason when declining) or their testimony, and a reminder 3 days before an open post comes down, with a link to renew it. (See `supabase/updates/2026-12-10-poster-emails.sql`.)
- **Editing posts.** Authors can edit their own posts from "My posts." Edited posts go back to a moderator for review; declined posts can be fixed and sent again. (See `supabase/updates/2026-12-10-edit-posts.sql`.)
- **Accounts and privacy.** Moderators can block an account from a post ("Block poster") and unblock it on the Review tab. Anyone can delete their own account and everything they posted from **Account**, and turn on a weekly Monday email of new prayer requests (with a one-click unsubscribe link). Prayer requests can be marked **Members only** so only signed-in people see them. Every post has a **Copy link** button for sharing a single post. (See `supabase/updates/2026-12-10-accounts-and-privacy.sql`.)
- **Testimonies.** When someone marks a prayer answered or a need met, they are invited to share a testimony, with a checkbox to let Follow Church share it publicly (in a service, newsletter or social media post). A moderator approves each testimony on the Review tab before it appears; moderators can see on the card whether sharing is OK. Answered prayers and met needs with an approved testimony stay on the board. (See `supabase/updates/2026-11-19-testimonies.sql`.)
- Prayer requests can hide the poster's name from other readers. Moderators can still see it.

- **Moderators get an email** when a new post is waiting for review or a post is reported (see `supabase/updates/2026-11-13-review-alerts.sql`; it needs a Resend key saved in Supabase's Vault as `resend_alerts_key`).
- **Moderators also get an email when someone creates an account** (once they confirm their email address), showing the new member’s email. (See `supabase/updates/2026-11-19-new-account-alerts.sql`.)

**Live at:** https://oneanother.follow-church.com (short link: follow-church.com/oneanother).
Hosted on GitHub Pages from the `docs` folder. `docs/CNAME` holds the custom address, so keep that file.

## What's in this folder

| Path | What it is |
|---|---|
| `docs/` | The website: plain HTML, CSS and JavaScript. No build step. GitHub Pages serves this folder, which is why it's called `docs`. |
| `docs/config.js` | **The only file you edit**: Supabase keys, church name, brand colors. |
| `supabase/schema.sql` | The database tables and security rules. You run it once. |
| `supabase/updates/` | Changes for a database that's already running (run each once, oldest first). New installs only need `schema.sql`. |

With no Supabase keys in `config.js`, the site runs in **demo mode**: sample posts, nothing saved, and you're a moderator as soon as you sign in.

## Going live (about 30 minutes)

### 1. Create the database (Supabase, free tier)
1. Create an account at supabase.com and start a **New project**. Save the database password somewhere safe.
2. Open **SQL Editor → New query**, paste all of `supabase/schema.sql`, and click **Run**.
3. Open **Project Settings → API**. Copy the **Project URL** and the **anon public** key into `docs/config.js`.
   The anon key is meant to be public. The security rules in the schema protect the data. Never put the `service_role` key in the site.

### 2. Put the site online with GitHub Pages (free)
1. On github.com, click **New repository**. Name it `one-another-board` and choose **Public**. Pages on a free account needs a public repository, and nothing in this project is secret.
2. Upload everything in this folder to the repository, either by dragging the files onto the repository page or by pushing with git.
3. In the repository, open **Settings → Pages**. Under **Build and deployment**, choose **Deploy from a branch**, pick **main** and **/docs**, and click **Save**.
4. After a minute or two the address appears at the top of that page, for example `https://yourname.github.io/one-another-board/`. Turn on **Enforce HTTPS** if it's offered.

Any change you push to `main` after that goes live within a couple of minutes. To use your own address (for example `board.yourchurch.org`), enter it under **Settings → Pages → Custom domain** and follow GitHub's DNS instructions.

Netlify or Cloudflare Pages also work: upload the `docs` folder.

### 3. Connect sign-in to your site address
In Supabase, open **Authentication → URL Configuration**:
- **Site URL:** your full site address, **including the repository name and the ending slash**, for example `https://yourname.github.io/one-another-board/`
- **Redirect URLs:** add the same address. While testing on your computer, also add `http://localhost:8642`.

If you move to a custom domain later, update both settings.

### 4. Set up email before launch (important)
Supabase's built-in email sender only sends a handful of sign-in emails per hour, which is fine for testing but not for a congregation. Before you announce the board:
- Go to **Authentication → Emails → SMTP Settings** and connect an email service (for example Resend, Postmark, SendGrid or your church's Google Workspace / Microsoft 365).
- Optionally edit the **Magic Link** email template so it mentions your church by name.

### 5. Make yourself a moderator
1. Visit the live site and sign in once with your email.
2. In Supabase **SQL Editor**, run this with your email:
   ```sql
   insert into public.moderators (user_id)
   select id from auth.users where email = 'you@yourchurch.org';
   ```
3. Reload the site. You'll see **Moderator** next to your name and a **Review** tab.

After that, you can add and remove moderators on the site: open the **Review** tab and use the **Moderators** section (needs `supabase/updates/2026-12-09-manage-moderators.sql`). If the person doesn't have an account yet, they get an email invitation with the church code and become a moderator once they create and confirm an account with that address; invitations expire after 14 days (needs `supabase/updates/2026-12-09-moderator-invites.sql`). All moderators get an email whenever someone is added or removed, and the last moderator can't be removed.

You can also do it in SQL: `delete from public.moderators where user_id = (select id from auth.users where email = '...');` removes one.

### 6. Optional: stop spam sign-ups
In **Authentication → Attack Protection**, turn on CAPTCHA (Cloudflare Turnstile is free) if you see fake sign-ups. You'd then need a small change to the sign-in form, so ask before turning it on.

## Keeping the free database awake
Supabase pauses free projects after about a week with no activity, and the board stops working until someone clicks **Resume project** in the Supabase dashboard. The GitHub Action in `.github/workflows/keep-supabase-awake.yml` asks the board for one post every Monday and Thursday so that doesn't happen. You can also run it by hand from the repository's **Actions** tab. If a run fails, check whether the project was paused. GitHub turns off scheduled Actions in repositories with no commits for 60 days; if that happens, it will say so on the Actions tab with a button to turn it back on.

## Backups
The free Supabase plan doesn't keep backups you can download, so a GitHub Action (`.github/workflows/weekly-backup.yml`) saves one every Sunday. It holds the board's tables and the accounts. Because this repository is public and the backup includes people's emails and posts, it's **encrypted with your passphrase** before it's saved. Each backup is kept for 90 days, under **Artifacts** on that week's run in the repository's **Actions** tab.

**One-time setup** (in GitHub: the repository → **Settings → Secrets and variables → Actions → New repository secret**):
1. `SUPABASE_DB_URL`: in Supabase, click **Connect** at the top, choose **Direct** ("Connection string"), then under **Connection Method** choose **Session pooler**, and copy the connection string. Replace `[YOUR-DATABASE-PASSWORD]` with your database password. If you don't know it, reset it under **Project Settings → Database**; that doesn't affect the board.
2. `BACKUP_PASSPHRASE`: a long passphrase. Save it in your password manager. **Without it, the backups can't be opened.**
3. On the **Actions** tab, open **Weekly backup** and click **Run workflow** to make the first backup.

**Opening a backup:** download the artifact, unzip it, then on a Mac with the GnuPG and Postgres tools installed:
```bash
gpg --decrypt one-another-board-YYYY-MM-DD.dump.gpg > board.dump
pg_restore --list board.dump
```
To restore into a fresh Supabase project, run `supabase/schema.sql` and the files in `supabase/updates/` first, then restore just the data you need with `pg_restore --data-only --no-owner --dbname "<connection string>" board.dump`. Ask for help before restoring over the live board.

## Changing the look
Edit `docs/config.js`:
- `churchName`, `boardName`, `tagline`: the header text.
- `brand.primary` (#0066FF) is used for buttons, links and prayer requests. `brand.secondary` (#0A1650) is the header band and headings. `brand.neutral` (#BCBCBD) is used for lines and borders. `brand.primaryOnDark` is a lighter blue for dark mode.

Upload or push the change to GitHub, and it goes live within a couple of minutes.

## Built-in safety rules
- Browsers can't read or write the tables directly. Everything goes through one read-only view and a small set of database functions that check who is asking.
- Contact details are only sent to signed-in people.
- Each person can add up to 5 posts a day (moderators are exempt).
- Only the author or a moderator can change or remove a post. Approving, declining and removing are moderator-only.

## Trying it on your computer
Open a terminal in this folder and run:
```
ruby -run -e httpd docs -p 8642
```
Then visit http://localhost:8642.

## Ideas for later
- Email the poster when someone prays for their request or responds to a need.
- Sign in with Google.
