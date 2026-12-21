# Portal

A beautiful, tasteful, delightful terminal for people who love well made things.

https://github.com/user-attachments/assets/c9829fa6-da3b-4339-a564-af6d8da1fb35

Every command gets its own block. The command, the output, the exit status.
All together. Which seems rather obvious once you’ve used it.

I like being able to quit my terminal. I’d rather that didn’t also quit
everything I was doing in it.

So [Rex] runs the shells. Portal does the rest.

## Try it

You’ll need an Apple Silicon Mac running macOS 26 or newer. Install [Rex]
in `/Applications` and open it once.

> [!IMPORTANT]
> This is **1.0.0-rc.3**. I’ve tested it with **Rex 1.0.1**, API 31, build
> `fd6318a2`. The streaming protocol is private, so Portal checks the exact
> build. If you update Rex you may have to wait for me to catch up.

[Download Portal for Mac](https://github.com/mxcl/portal/releases/download/v1.0.0-rc.3/Portal-1.0.0-rc.3-macos-arm64.zip), unzip it and drag **Portal.app** into Applications.

Or build it with Xcode, Rust (edition 2024) and Python 3.

```console
$ git clone https://github.com/mxcl/portal.git
$ cd portal
$ PORTAL_SIGNING_IDENTITY=- ./scripts/build.sh
$ open .build/Portal.app
```

Try this in Portal.

```console
$ echo "$REX_BLOCK $$"
```

Quit Portal. Open it again. Hit ↑ and return.

Same Rex block. Same shell. Even the same PID.

`⌘W` closes a tab. `⌘⇧T` reopens it. **Exit Terminal Session** actually
quits the shell.

## Remote shells

With Tailscale in `/Applications`, open **Settings → Hosts**. Portal looks
for compatible Rex servers on your online, untagged devices. It checks
Rex’s saved endpoints, direct servers on port 7297 and Rex’s built-in
`rex-…` Tailscale nodes.

Check the starting folder and click **Pair**. Use **File → New Terminal
Session** to open a shell. Portal saves the device and Rex server identities
on this Mac. If either changes, verify the new machine before you forget
the old pairing and pair again. Forgetting a host leaves its shells running.

## A few things

* I use zsh. That’s what I’ve tested.
* Completions work out of the box. [Fig] completion scripts can run code
  as you type, so you have to turn those on yourself.
* Portal does its own line editing. If you want a regular prompt in Rex,
  give it its own shell.
* Your shell carries on while Portal is closed. Some of the output it
  prints in the meantime may be missing when you get back.

More in the [release notes](BETA.md), including what gets saved on disk and
how to clear it. If you’re curious, [here’s how it works](REX.md).

## Where’s Stargate?

[Over here.](https://github.com/mxcl/stargate) I still use it as my main
terminal/git-viewer/project-manager app. If you just want the terminal,
you’re in the right place.

[Rex]: https://www.superlogical.com/rex
[Fig]: https://github.com/withfig/autocomplete
