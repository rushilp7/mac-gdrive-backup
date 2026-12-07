# Create your Google sign-in client (about 5 minutes, free)

rclone needs an OAuth "client" to sign in to Google Drive on your behalf. rclone's
built-in shared client is being retired, so you make your own. You only do this
once.

> **Keep using the same client forever.** With the `drive.file` scope, Google only
> lets the client that uploaded the files see them. Switching clients later means
> uploading everything again. The installer saves a copy of the client file in
> `~/.mac-backup/`, which is backed up.

1. **Create a project.** Go to https://console.cloud.google.com/projectcreate,
   name it e.g. "Mac Backup" and click **Create**. Make sure it's the selected
   project in the top bar.
2. **Turn on the Drive API.** Go to
   https://console.cloud.google.com/apis/library/drive.googleapis.com and click
   **Enable**.
3. **Set up the consent screen.** Go to https://console.cloud.google.com/auth/overview
   and click **Get started**:
   - App name: "Mac Backup". Support email: yours.
   - Audience: **External**.
   - Contact email: yours. Agree to the terms and click **Create**.
4. **Allow only the `drive.file` scope.** In the left menu click **Data Access** →
   **Add or remove scopes**. Under *Manually add scopes*, paste
   `https://www.googleapis.com/auth/drive.file`, then **Add to table** → **Update**
   → **Save**.
5. **Add yourself as a test user.** In the left menu click **Audience**, then
   *Test users* → **+ Add users** → your Gmail → **Save**.
6. **Create the client.** In the left menu click **Clients** → **Create client**,
   pick Application type **Desktop app**, click **Create**, then
   **Download JSON**.

Then run `./install.sh ~/Downloads/client_secret_*.json`.

When you sign in, Google will say **"Google hasn't verified this app."** That's
expected, because it's your own private app. Click **Continue**.

## Testing vs. published (the monthly sign-in)

While the app is in **Testing** (step 5), Google expires each sign-in after
**7 days**. The backup handles this: when a backup is due, you get a notification
to open **Mac Backup Sign-In** and click Allow.

To avoid that, **publish** the app (Audience → **Publish app**). `drive.file` is
a non-sensitive scope, so Google doesn't review the app, but it does ask for a
home page, privacy policy and terms of service URL on a domain you control,
listed under *Branding → Authorized domains*. A free GitHub Pages site works.
Once it's published, sign-ins don't expire.
