# m33sh0-engine

Public runner for a private Android crawler. This repo contains only scripts and the
workflow; it holds no data. At run time the workflow fetches its inputs and saved
emulator state from a private repository using the `PRIVATE_REPO_TOKEN` secret, and
writes results to a private destination. Nothing sensitive is committed, logged or
uploaded as an artifact here.

Runs: `.github/workflows/crawl.yml` (scheduled daily + manual).
