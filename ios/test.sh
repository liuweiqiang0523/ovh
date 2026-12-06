#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
build_dir=$(mktemp -d)
trap 'rm -rf -- "$build_dir"' EXIT
swiftc -warnings-as-errors OVHPanel/{PanelAddress,PanelAPI,DashboardModel,NetworkPrivacy,WatchData,ServiceAPI,ServiceReceiptStore,ServiceManagementModel,SupportData,SupportModel}.swift Tests/*.swift -o "$build_dir/panel-tests"
"$build_dir/panel-tests"
python3 lint-sources.py
