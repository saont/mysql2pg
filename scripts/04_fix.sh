#!/usr/bin/env bash
# ============================================================
# 04_fix.sh —— 执行 04_fix.sql（注入 WORKDIR 路径后运行）
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f ./00_env.local.sh ]]; then source ./00_env.local.sh; else source ./00_env.sh; fi

TPL="$(pwd)/04_fix.sql"
RUNTIME="$WORKDIR/04_fix.runtime.sql"
LOG="$LOGDIR/04_fix_$(date +%Y%m%d_%H%M%S).log"

[[ -f "$OUTDIR/column_meta.tsv" ]] || {
  echo "[X] 缺少 $OUTDIR/column_meta.tsv，请先跑 ./01_assess.sh" >&2; exit 1;
}
[[ -f "$OUTDIR/on_update_columns.tsv" ]] || {
  echo "[X] 缺少 $OUTDIR/on_update_columns.tsv，请先跑 ./01_assess.sh" >&2; exit 1;
}

# Windows 路径转义：psql 的 \copy 里反斜杠会被吞，统一成正斜杠
W="${WORKDIR//\\//}"
# Git Bash / Cygwin 下拿到的是 /c/... 形式，Windows 版 psql 认不出来，转成 C:/...
if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]]; then
  command -v cygpath >/dev/null 2>&1 && W="$(cygpath -m "$WORKDIR")"
fi
sed "s#__WORKDIR__#${W}#g" "$TPL" > "$RUNTIME"

banner "执行加载后修正"
echo "目标: $PGHOST:$PGPORT/$PGDATABASE"
echo "日志: $LOG"
echo

set +e
"${PSQL[@]}" -f "$RUNTIME" 2>&1 | tee "$LOG"
RC=${PIPESTATUS[0]}
set -e

banner "修正结束 (退出码 $RC)"
echo "WARNING/NOTICE 数量: $(grep -cE 'WARNING|NOTICE' "$LOG" || true)"
grep -E 'WARNING' "$LOG" | head -20 || true
echo
echo "重点看这四处："
echo "  1. 第 2 节 '序列落后检查' 必须 0 行"
echo "  2. 第 3 节 WARNING 里列出的列 —— 需要人工决定清洗还是保留可空"
echo "  3. 第 4 节 '未能自动还原的默认值' 清单"
echo "  4. 第 7.1 节 'PG 侧无主键表' 必须为空"
