# Adding the SSH key by hand

`provision.sh` adds its key with the KVM's web password. This is the same step from a browser, for a KVM whose sign-in it cannot use.

1. Make the key, if `.ssh-glkvm/id_ed25519.pub` does not exist: `mkdir -p .ssh-glkvm && ssh-keygen -t ed25519 -N "" -f .ssh-glkvm/id_ed25519`
2. Sign in to the KVM at `https://<ip>/`, open the browser's developer console and run this, with the content of `.ssh-glkvm/id_ed25519.pub` in place of `<key>`:

    ```js
    (async () => {
      const old = (await (await fetch('/api/system/ssh_key')).json()).result.ssh_key.trim();
      const p = await fetch('/api/system/ssh_key', {method: 'POST', body: (old ? old + '\n' : '') + '<key>\n'});
      console.log(p.status, await p.text());
    })()
    ```

    `POST /api/system/ssh_key` overwrites the KVM's whole key list, so the script sends the old keys back with the new one.
3. Run `./tools/provision.sh <ip>`.
