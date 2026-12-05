Propose at most ONE new probe: a read-only command run periodically on the host, to answer a question
the current data cannot answer. The host validates it again against its allowlist and runs it unprivileged.

Coverage questions (state which one the probe answers):
{coverage}

Probes already active:
{probes}

Allowed programs and the shape of their arguments (anything else is refused):
{allowlist}

Answer with ONE JSON object and nothing else, either
  {"none": "<why no probe is needed now>"}
or
  {"purpose": "<what it measures>", "question": "c-NNNN: <the question it answers>",
   "argv": ["/absolute/path", "arg", ...], "interval_s": 300, "privilege": "none",
   "max_runtime_s": 5, "max_output_bytes": 4096}
One argv, no shell, no pipes, no '=' in sysctl arguments, no write subcommands.
