#!/usr/bin/env bash
# Runs every step in order. Safe to re-run: each step skips what already exists.
#   bash infra/deploy.sh 2>&1 | tee ~/deploy.log
set -e
cd "$(dirname "$0")"
for s in 01-foundry.sh 02-models.sh 03-entra.sh 04-apim.sh 05-gateway.sh 06-smoke.sh; do
  bash "$s"
done
