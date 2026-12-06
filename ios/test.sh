#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
build_dir=$(mktemp -d)
trap 'rm -rf -- "$build_dir"' EXIT
swiftc -warnings-as-errors OVHPanel/{PanelAddress,PanelAPI,DashboardModel,QueueInspection,NetworkPrivacy,WatchData,ServiceAPI,ServiceReceiptStore,ServiceManagementModel,SupportData,SupportModel,AccountInventoryData,AccountInventoryModel}.swift Tests/*.swift -o "$build_dir/panel-tests"
# Run Tests/verify-queue-expiry.py with Python and Go to verify the shared
# expiry oracle against the watcher; the Swift suite needs no Go toolchain.
TZ=America/Los_Angeles "$build_dir/panel-tests"
python3 lint-sources.py
