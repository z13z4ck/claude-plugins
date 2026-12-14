#!/bin/bash
# Copy the review context into the run's workspace. A case's add_dirs only grants
# reads at its absolute path, which the agent and its advisor are never told.
set -euo pipefail
cp -R "$(dirname "$0")/review" .
