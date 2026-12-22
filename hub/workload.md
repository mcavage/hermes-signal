# hermes-signal workload kit

> **You probably want [`mcavage/hermes-signal`](https://hub.docker.com/r/mcavage/hermes-signal).** That kit set is this workload plus Docker's `docker/inference` mixin (Docker AI Models), and is what to run.

This is the workload half: Hermes Agent and Signal (signal-cli) with Hermes (DHI Python 3.14), signal-cli (DHI Java 25), and optional Chromium Headless Shell or Lightpanda in separate locked-down containers, daily 00:30 PT image self-upgrades, MCP gateway wiring, mixin sidecar support, and no credentials of its own. Use it directly if you want to bring your own model mixin.

```bash
sbx run mcavage/hermes-signal-workload:latest --kit <your model mixin>
```

Kit arguments, tags and security notes are the same as for [`mcavage/hermes-signal`](https://hub.docker.com/r/mcavage/hermes-signal). Source and docs: **[github.com/mcavage/hermes-signal](https://github.com/mcavage/hermes-signal)**.

*An independent project. Not affiliated with or endorsed by Nous Research, Signal Messenger or Docker.*
