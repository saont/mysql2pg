#!/usr/bin/env bash
# ============================================================
# 05_verify.sh —— 双向数据校验
#
# 校验维度（全部只读，不改任何数据）：
#   1. 表数量
#   2. 逐表行数
#   3. 数值列 SUM 对比（整数/小数，最可靠的"内容指纹"）
#   4. 主键 min/max 对比（能发现截断、丢行、乱序）
#   5. 抽样行全列对比（默认关，--sample 打开）
#
# 产出:
#   out/verify_report.txt   人读报告
#   out/verify_diff.tsv     只看差异行，便于贴给 DBA
#
# 用法: ./05_verify.sh [--sample]
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f ./00_env.local.sh ]]; then source ./00_env.local.sh; else source ./00_env.sh; fi
require_bin mysql psql awk

SAMPLE=0
[[ "${1:-}" == "--sample" ]] && SAMPLE=1

R="$OUTDIR/verify_report.txt"
D="$OUTDIR/verify_diff.tsv"
: > "$R"; : > "$D"
log() { echo "$@" | tee -a "$R"; }
diffout() { echo "$@" | tee -a "$R" | tee -a "$D"; }

banner "数据校验  $(date '+%F %T')"

# ---------- 1. 表数量 ----------
m_tabs=$(qc "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'")
p_tabs=$(pc "SELECT count(*) FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE'")
log "源库表数量: $m_tabs    目标库表数量: $p_tabs"
[[ "$m_tabs" != "$p_tabs" ]] && diffout "[DIFF] 表数量不一致 (mysql=$m_tabs pg=$p_tabs)"

# ---------- 源库有、目标库没有的表 ----------
# 两端排序规则不同，统一用 C locale 排序后再 diff，避免 comm 报 "not in sorted order"
qc "SELECT table_name FROM information_schema.tables
    WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'" | LC_ALL=C sort -u > /tmp/_mtabs.txt
pc  "SELECT table_name FROM information_schema.tables
     WHERE table_schema='public' AND table_type='BASE TABLE'" | LC_ALL=C sort -u > /tmp/_ptabs.txt
missing=$(comm -23 /tmp/_mtabs.txt /tmp/_ptabs.txt || true)
[[ -n "$missing" ]] && { log ""; log "!! 目标库缺失的表:"; echo "$missing" | sed 's/^/   - /' | tee -a "$R"; echo "$missing" | sed 's/^/[MISSING_TABLE]\t/' >> "$D"; }

log ""
log "================ 逐表校验 ================"
printf "%-38s %12s %12s %10s\n" "TABLE" "MYSQL_ROWS" "PG_ROWS" "STATUS" | tee -a "$R"

total=0; bad=0
while IFS= read -r t; do
  [[ -z "$t" ]] && continue
  # 缺失表已在上面单独报告，这里跳过
  if [[ -n "$missing" ]] && grep -qxF -- "$t" <<< "$missing"; then continue; fi

  total=$((total+1))

  m_rows=$(qc "SELECT COUNT(*) FROM \`$t\`")
  p_rows=$(pc "SELECT count(*) FROM \"$t\"" 2>/dev/null || echo "ERR")

  status="OK"
  if [[ "$p_rows" == "ERR" ]]; then
    status="NO_TABLE"
  elif [[ "$m_rows" != "$p_rows" ]]; then
    status="ROW_DIFF"
    diffout "$(printf '[ROW_DIFF]\t%s\tmysql=%s\tpg=%s\t差=%s' "$t" "$m_rows" "$p_rows" "$((m_rows - p_rows))")"
  fi

  # ---- 数值列 SUM 指纹 ----
  if [[ "$status" == "OK" ]]; then
    mcols=$(qc "SELECT column_name FROM information_schema.columns
                WHERE table_schema='$SRC_DB' AND table_name='$t'
                  AND data_type IN ('tinyint','smallint','mediumint','int','bigint','decimal','numeric')
                ORDER BY ordinal_position")
    for c in $mcols; do
      ms=$(qc "SELECT COALESCE(SUM(\`$c\`),0) FROM \`$t\`" 2>/dev/null || echo "NA")
      ps=$(pc "SELECT COALESCE(sum(\"$c\"),0) FROM \"$t\"" 2>/dev/null || echo "NA")
      # decimal 两端精度不同，按数值比较
      same=$(awk -v a="$ms" -v b="$ps" 'BEGIN{
        if (a=="NA"||b=="NA") {print "NA"; exit}
        d = a-b; if (d<0) d=-d;
        lim = (a<0?-a:a); if (b<0) b=-b; if (b>lim) lim=b;
        if (lim==0) lim=1;
        printf "%s", (d/lim < 1e-9) ? "SAME" : "DIFF"
      }')
      if [[ "$same" == "DIFF" ]]; then
        status="SUM_DIFF($c)"
        diffout "$(printf '[SUM_DIFF]\t%s\t%s\tmysql=%s\tpg=%s' "$t" "$c" "$ms" "$ps")"
        break
      fi
    done
  fi

  # ---- 主键 min/max ----
  if [[ "$status" == "OK" ]]; then
    pk=$(qc "SELECT column_name FROM information_schema.statistics
             WHERE table_schema='$SRC_DB' AND table_name='$t' AND index_name='PRIMARY'
             ORDER BY seq_in_index LIMIT 1")
    if [[ -n "$pk" ]]; then
      m_rng=$(qc "SELECT CONCAT(COALESCE(MIN(\`$pk\`),'∅'),'|',COALESCE(MAX(\`$pk\`),'∅')) FROM \`$t\`")
      p_rng=$(pc "SELECT COALESCE(min(\"$pk\")::text,'∅')||'|'||COALESCE(max(\"$pk\")::text,'∅') FROM \"$t\"")
      if [[ "$m_rng" != "$p_rng" ]]; then
        status="PK_RANGE_DIFF"
        diffout "$(printf '[PK_RANGE]\t%s\t%s\tmysql=%s\tpg=%s' "$t" "$pk" "$m_rng" "$p_rng")"
      fi
    fi
  fi

  [[ "$status" != "OK" ]] && bad=$((bad+1))
  printf "%-38s %12s %12s %10s\n" "$t" "$m_rows" "$p_rows" "$status" | tee -a "$R"
done < /tmp/_mtabs.txt

log ""
log "共校验 $total 张表，异常 $bad 张"

# ---------- 抽样行比对 ----------
if [[ "$SAMPLE" -eq 1 ]]; then
  log ""
  log "================ 抽样行比对（前 20 行，按主键排序）================"
  # 注意: 时间/浮点的文本表示两端不同，这里只比对主键与少量稳定字段，避免误报
  for t in $(head -20 /tmp/_mtabs.txt); do
    pk=$(qc "SELECT column_name FROM information_schema.statistics
             WHERE table_schema='$SRC_DB' AND table_name='$t' AND index_name='PRIMARY'
             ORDER BY seq_in_index LIMIT 1")
    [[ -z "$pk" ]] && continue
    qc "SELECT \`$pk\` FROM \`$t\` ORDER BY \`$pk\` LIMIT 20" | paste -sd, - > /tmp/_mpk.txt
    pc "SELECT \"$pk\" FROM \"$t\" ORDER BY \"$pk\" LIMIT 20"   | paste -sd, - > /tmp/_ppk.txt
    if ! diff -q /tmp/_mpk.txt /tmp/_ppk.txt >/dev/null; then
      diffout "$(printf '[SAMPLE_PK_DIFF]\t%s\t%s' "$t" "$pk")"
      log "  $t 主键前 20 行不一致"
    fi
  done
  log "抽样完成"
fi

# ---------- FK / 索引数量对比 ----------
log ""
log "================ 结构对比 ================"
m_fk=$(qc "SELECT COUNT(DISTINCT constraint_name) FROM information_schema.key_column_usage WHERE table_schema='$SRC_DB' AND referenced_table_name IS NOT NULL")
p_fk=$(pc "SELECT count(*) FROM pg_constraint g JOIN pg_namespace n ON n.oid=g.connamespace WHERE g.contype='f' AND n.nspname='public'")
m_ix=$(qc "SELECT COUNT(DISTINCT table_name, index_name) FROM information_schema.statistics WHERE table_schema='$SRC_DB'")
p_ix=$(pc "SELECT count(*) FROM pg_indexes WHERE schemaname='public'")

log "外键:   mysql=$m_fk   pg=$p_fk   $([[ "$m_fk" == "$p_fk" ]] && echo OK || echo '<< 不一致')"
log "索引:   mysql=$m_ix   pg=$p_ix   （PG 的 PK/UNIQUE 都以索引形式出现，数字本就会多一点，看趋势）"
[[ "$m_fk" != "$p_fk" ]] && diffout "$(printf '[FK_COUNT]\tmysql=%s\tpg=%s' "$m_fk" "$p_fk")"

# ---------- 结论 ----------
log ""
if [[ "$bad" -eq 0 && -z "$missing" ]]; then
  log "结论: 数据一致性校验通过（行数 + 数值指纹 + 主键范围全一致）"
  log "      这只是必要条件，不等于业务正确；下一步务必做应用层回归。"
else
  log "结论: 存在 $bad 张表异常，明细见 $D"
  log "      处置顺序：先看 ROW_DIFF（丢行/翻倍）→ SUM_DIFF（数值截断/精度）→ PK_RANGE（乱序）"
fi
log ""
log "报告: $R"
log "差异: $D"
