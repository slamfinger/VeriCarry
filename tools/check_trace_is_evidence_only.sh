#!/bin/sh
# Trace logs are external evidence, not runtime input (discipline check 2026-11-06).
#
# Allowed: RuntimeTraceLogger writes; EnvManager prints a human `tail -f` command.
# Forbidden: product code reading files under logs/ or reasoning from trace text.
# In-process state: use RuntimeLifecycleCoordinator.snapshot();
# cross-process state: read state/runtime.json.
set -eu
cd "$(dirname "$0")/.."

bad=$(grep -rn --include="*.swift" "native_mlx_trace" VeriCarry/ \
      | grep -v "Observability/TraceLogger.swift" \
      | grep -v "System/EnvManager.swift" \
      | grep -vE ':[0-9]+:[[:space:]]*//' || true)
if [ -n "$bad" ]; then
  echo "FAIL: 产品源码引用了 trace 日志路径"
  echo "$bad"
  exit 1
fi

bad=$(grep -rn --include="*.swift" -E "contentsOfFile|forReadingAtPath|String\(contentsOf" VeriCarry/ \
      | grep -iE "logs|trace" || true)
if [ -n "$bad" ]; then
  echo "FAIL: 产品源码读取日志文件"
  echo "$bad"
  exit 1
fi

echo "PASS: trace 日志在产品源码中只写不读"

# Test-side trace reads are device evidence, not runtime input — but not free:
# a format change or denoise silently kills assertions. Only registered batteries stay;
# a new reader fails the check, forcing a decision on which structured surface to use.
allowed="
VeriCarryTests/CancelPathSupport.swift
VeriCarryTests/RealModelStreamingCancelRetryE2ETests.swift
VeriCarryTests/BranchFork/BranchForkTests.swift
VeriCarryTests/GenerationCompletionRealModelE2ETests.swift
VeriCarryTests/LiveSessionCeilingEvictionRealModelTests.swift
VeriCarryTests/ToolEchoContinuationRealModelE2ETests.swift
"
# Only real file reads / text parsing count; `CancelTrace.shortID` is a pure string helper.
readers=$(grep -rn --include="*.swift" -E \
  "native_mlx_trace|CancelTrace\.(size|lines|window|count|waitForLine|token|timestamp|shortArriveID)" \
  VeriCarryTests/ \
  | grep -vE ':[0-9]+:[[:space:]]*//' \
  | cut -d: -f1 | sort -u || true)
unexpected=""
for file in $readers; do
  case "$(printf '%s\n' "$allowed")" in
    *"$file"*) ;;
    *) unexpected="$unexpected$file\n" ;;
  esac
done
if [ -n "$unexpected" ]; then
  echo "FAIL: 未登记的测试文件在解析 trace 文本（请改用结构化读数，或登记理由）"
  printf '%b' "$unexpected"
  exit 1
fi
echo "PASS: trace 读取方都在登记清单内（$(printf '%s\n' $readers | wc -l | tr -d ' ') 个真机电池）"
