#!/bin/bash

DATE=$(date -u '+%F')
jq -r .response log/$DATE/$(ls log/$DATE | tail -1) | jq -c '[ .result.status.empire.rpc_count, .result.status.server.rpc_limit | tonumber ]'
