#!/usr/bin/env bash
# ============================================================
# 02_dump.sh —— 源库导出（两条路径共用）
#
# 路径 A（默认，推荐）：只用 pgloader 直连，本脚本只做**归档备份**，
#   目的是出事能回到原点，以及留一份 DDL 供人工核对。
#
# 路径 B（--tsv）：额外按表导出 TSV，供 PG 侧 COPY FROM 加载。
#   适用于 schema 复杂、需要逐表控制映射的场景。
#   注意：mysqldump --tab 需要 MySQL 服务端 FILE 权限，
#        且落盘路径受 secure_file_priv 限制 —— 脚本会先检查。
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f ./00_env.local.sh ]]; then source ./00_env.local.sh; else source ./00_env.sh; fi
require_bin mysql mysqldump

TSV=0
[[ "${1:-}" == "--tsv" ]] && TSV=1

DUMP="$WORKDIR/dump"
mkdir -p "$DUMP"

banner "导出源库 $SRC_DB"

# ---------- 探测版本，决定 mysqldump 参数 ----------
VER=$("${MYSQL[@]}" -N -B -e "SELECT VERSION()")
say_ver="MySQL 服务端: ${VER}"
echo "$say_ver"

EXTRA=()
if [[ "$VER" == *MariaDB* ]]; then
  echo "检测到 MariaDB：不使用 GTID 相关参数"
else
  # MySQL 5.6+ 才有 GTID 选项；不加会把 GTID 写入 dump 导致目标端报错
  EXTRA+=(--set-gtid-purged=OFF)
  # mysqldump 8.0 客户端连接 5.7 服务端时需要关掉列统计查询
  if mysqldump --version | grep -q 'Distrib 8\.'; then
    EXTRA+=(--column-statistics=0)
  fi
fi

# ---------- 完整逻辑备份（DDL + 数据 + 例程）----------
banner "1/2 完整逻辑备份（归档用）"
FULL="$DUMP/${SRC_DB}_full_$(date +%Y%m%d_%H%M%S).sql.gz"

"${MYSQLDUMP[@]}" \
  --single-transaction \
  --quick --skip-lock-tables \
  --default-character-set=utf8mb4 \
  --hex-blob \
  --no-tablespaces \
  --routines --triggers --events \
  --tz-utc \
  ${EXTRA[@]+"${EXTRA[@]}"} \
  "$SRC_DB" | gzip -1 > "$FULL"

ls -lh "$FULL"
echo "完整性校验:"
echo "  gzip -t $FULL  →  $(gzip -t "$FULL" && echo OK || echo FAILED)"
echo "  末尾应有 '-- Dump completed'："
zcat "$FULL" | tail -3 | sed 's/^/    /'

# 单独留一份纯 DDL，方便人工比对 PG 建表语句
zcat "$FULL" | awk '
  /^CREATE TABLE/ {p=1}
  p {print}
  p && /;[[:space:]]*$/ {p=0; print ""}
' > "$DUMP/${SRC_DB}_schema.sql"
echo "纯 DDL 已提取: $DUMP/${SRC_DB}_schema.sql  ($(grep -c '^CREATE TABLE' "$DUMP/${SRC_DB}_schema.sql" || true) 张表)"

# ---------- 路径 B：分表 TSV ----------
if [[ "$TSV" -eq 1 ]]; then
  banner "2/2 分表 TSV 导出（COPY 路径）"

  SFP=$("${MYSQL[@]}" -N -B -e "SELECT @@secure_file_priv")
  echo "MySQL secure_file_priv = '${SFP}'"
  if [[ -z "$SFP" || "$SFP" == "NULL" ]]; then
    echo "[X] secure_file_priv 为空或 NULL，服务端禁止 OUTFILE，路径 B 不可用。" >&2
    echo "    改用 pgloader 直连（路径 A）。或者让 DBA 放开 secure_file_priv 后重试。" >&2
    exit 1
  fi

  TSDIR="$DUMP/tsv"
  rm -rf "$TSDIR"; mkdir -p "$TSDIR"
  echo "TSV 将写入服务端目录: $SFP  （文件名: ${SRC_DB}__<table>.tsv）"

  TABLES=$(qc "SELECT table_name FROM information_schema.tables
               WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE' ORDER BY table_name")
  total=$(echo "$TABLES" | wc -l | tr -d ' ')
  i=0
  for t in $TABLES; do
    i=$((i+1))
    printf '\r  导出 %d/%d  %-50s' "$i" "$total" "$t"
    "${MYSQLDUMP[@]}" --no-create-info --tab="${SFP}" \
      --fields-terminated-by='\t' \
      --fields-escaped-by='\\' \
      --fields-enclosed-by='' \
      --lines-terminated-by='\n' \
      "$SRC_DB" "$t" >/dev/null
  done
  echo

  # mysqldump --tab 生成在 ${SFP}/<table>.txt，重命名带库前缀避免多库冲突
  for f in "${SFP}"/*.txt; do
    [[ -e "$f" ]] || continue
    mv "$f" "${TSDIR}/${SRC_DB}__$(basename "$f" .txt).tsv"
  done
  echo "已导出 $(ls -1 "$TSDIR" | wc -l | tr -d ' ') 个 TSV 到 $TSDIR"
  echo
  echo "提醒: TSV 中 NULL 表示为 \\N（与 PG COPY 默认一致），但零日期仍是 '0000-00-00'，"
  echo "      COPY 会直接报错。加载前必须清洗，见 04_fix.sql 中的 pre_copy_clean 说明。"
fi

banner "导出完成"
echo "归档目录: $DUMP"
echo "下一步: 03_load.sh（pgloader 直连加载）"
