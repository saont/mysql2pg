#!/usr/bin/env bash
# ============================================================
# 06_cutover.sh —— 割接前门禁检查
#
# 在把应用连接串从 MySQL 切到 PostgreSQL 之前，跑这一遍。
# 任何一项 FAIL 都不许切。
#
# 用法: ./06_cutover.sh
# 产出: out/cutover_record.txt   —— 割接记录，留档
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f ./00_env.local.sh ]]; then source ./00_env.local.sh; else source ./00_env.sh; fi

R="$OUTDIR/cutover_record.txt"
: > "$R"
log() { echo "$@" | tee -a "$R"; }
FAIL=0; WARN=0
ok()   { log "  [PASS] $*"; }
ng()   { log "  [FAIL] $*"; FAIL=$((FAIL+1)); }
wn()   { log "  [WARN] $*"; WARN=$((WARN+1)); }

banner "割接门禁检查  $(date '+%F %T %Z')"
log "源库: ${SRC_USER}@${SRC_HOST}:${SRC_PORT}/${SRC_DB}"
log "目标: ${DST_USER}@${DST_HOST}:${DST_PORT}/${DST_DB}"
log ""

# ---------- 1. 源库已停止写入 ----------
log "---- 1. 源库写入静默 ----"
active=$(qc "SELECT COUNT(*) FROM information_schema.processlist
             WHERE command NOT IN ('Sleep','Daemon','Binlog Dump')
               AND info IS NOT NULL
               AND info NOT LIKE '%processlist%'")
if [[ "${active:-0}" -eq 0 ]]; then
  ok "无活跃查询"
else
  ng "仍有 $active 个活跃连接在执行 SQL，业务未停干净："
  qc "SELECT id, user, host, command, LEFT(REPLACE(info,CHAR(10),' '),80)
      FROM information_schema.processlist
      WHERE command NOT IN ('Sleep','Daemon','Binlog Dump') AND info IS NOT NULL
        AND info NOT LIKE '%processlist%' LIMIT 10" \
    | while IFS=$'\t' read -r pid usr hst cmd info; do
        log "         ${pid}  ${usr}@${hst}  ${info}"
      done
fi

# binlog 位点是否还在推进（没有 binlog 权限就跳过）
b1=$(qc "SHOW MASTER STATUS" 2>/dev/null | awk -F'\t' '{print $2":"$3}' || true)
if [[ -n "$b1" ]]; then
  sleep 5
  b2=$(qc "SHOW MASTER STATUS" 2>/dev/null | awk -F'\t' '{print $2":"$3}' || true)
  if [[ "$b1" == "$b2" ]]; then
    ok "binlog 位点 5 秒未推进 ($b2)"
  else
    ng "binlog 仍在推进 ($b1 → $b2)，还有写入流量"
  fi
else
  wn "读不到 binlog 位点（权限不足或未开 binlog），请人工确认已停写"
fi

# ---------- 2. 最终增量同步 ----------
log ""
log "---- 2. 数据新鲜度 ----"
# 停机窗内应最后再做一次增量追平（见 docs/回滚与验收.md 的"二次追平"）
last=$(pc "SELECT COALESCE(max(stat_ts),'-') FROM (
             SELECT last_analyze AS stat_ts FROM pg_stat_user_tables
             LIMIT 1) s" 2>/dev/null || echo '-')
log "  目标库最近一次 ANALYZE: $last"
log "  提醒: 若停写后又跑过增量同步，必须重新执行 05_verify.sh，用『停写后』的校验结果，"
log "        而不是几小时前那次的结果。"

# ---------- 3. 序列全部就绪 ----------
log ""
log "---- 3. 序列就绪 ----"
seq_bad=$(pc "
WITH cols AS (
  SELECT c.table_schema, c.table_name, c.column_name,
         pg_get_serial_sequence(format('%I.%I', c.table_schema, c.table_name), c.column_name) AS seq
    FROM information_schema.columns c WHERE c.table_schema='public'
), stat AS (
  SELECT cols.*, (xpath('/row/max/text()',
      query_to_xml(format('SELECT max(%I) AS max FROM %I.%I', column_name, table_schema, table_name),
                   true,true,'')))[1]::text::bigint AS max_id
    FROM cols WHERE seq IS NOT NULL
)
SELECT count(*) FROM stat s
 WHERE COALESCE(pg_sequence_last_value(s.seq::regclass), 0) < COALESCE(s.max_id, 0)")
if [[ -z "${seq_bad}" ]]; then
  wn "序列检查无返回（目标库无自增列，或查询失败），请人工确认"
elif [[ "${seq_bad:-0}" -eq 0 ]]; then
  ok "所有序列 >= max(id)，不会出现主键冲突"
else
  ng "$seq_bad 个序列落后于 max(id) —— 切过去第一批 INSERT 就会重复键。重跑 04_fix.sh 第 2 节"
fi

# ---------- 4. 结构完整性 ----------
log ""
log "---- 4. 结构完整性 ----"
nopk=$(pc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
           WHERE c.relkind='r' AND n.nspname='public'
             AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid=c.oid AND i.indisprimary)")
[[ "${nopk:-0}" -eq 0 ]] && ok "无无主键表" || wn "$nopk 张表没有主键（应用 UPDATE/DELETE 会全表扫，且逻辑复制不支持）"

nullcols=$(pc "SELECT count(*) FROM information_schema.columns
               WHERE table_schema='public' AND is_nullable='YES'")
log "  可空列总数: $nullcols（需与 04_fix.sh 第 3 节的 WARNING 清单对照，确认没漏掉本该 NOT NULL 的）"

# ---------- 5. 逻辑对象 ----------
log ""
log "---- 5. 迁移后仍需人工补齐的对象 ----"
log "  PG 视图数  : $(pc "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.relkind='v' AND n.nspname='public'")"
log "  PG 触发器数: $(pc "SELECT count(*) FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE NOT t.tgisinternal AND n.nspname='public'")"
log "  源库视图数 : $(qc "SELECT COUNT(*) FROM information_schema.views WHERE table_schema='$SRC_DB'")"
log "  源库触发器 : $(qc "SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema='$SRC_DB'")"
log "  → 视图/存储过程/事件不会自动迁移，若两边数量差异大，确认业务是否依赖它们。"

# ---------- 6. 目标库容量与参数 ----------
log ""
log "---- 6. 目标库资源 ----"
pc "SELECT '  version          : '||version()"
pc "SELECT '  max_connections  : '||current_setting('max_connections')"
pc "SELECT '  shared_buffers   : '||current_setting('shared_buffers')"
pc "SELECT '  work_mem         : '||current_setting('work_mem')"
pc "SELECT '  max_wal_size     : '||current_setting('max_wal_size')"
pc "SELECT '  当前连接数        : '||count(*) FROM pg_stat_activity"
pc "SELECT '  库体积            : '||pg_size_pretty(pg_database_size(current_database()))"

# ---------- 7. 回滚预案就位 ----------
log ""
log "---- 7. 回滚预案 ----"
dump=$(ls -1t "${WORKDIR}/dump"/*_full_*.sql.gz 2>/dev/null | head -1 || true)
[[ -n "$dump" ]] && ok "源库全量备份存在: $(basename "$dump") ($(du -h "$dump" | cut -f1))" \
                 || wn "未找到源库全量备份，回滚将没有依据"
log "  确认以下三件事已做到（人工勾选）："
log "    [ ] 源库在切换后仍保留可写状态至少 24h（只读降级 / 保留原实例）"
log "    [ ] 应用有『连接串切换』开关，且不需要重新发版"
log "    [ ] 已明确回滚决策人和决策时限（建议 30 分钟内无重大问题才宣布成功）"

# ---------- 结论 ----------
log ""
log "================ 结论 ================"
if [[ "$FAIL" -eq 0 ]]; then
  log "门禁通过（WARN $WARN 项）。可以切换应用连接串。"
  log "切换后立即执行："
  log "  1. 观察 15 分钟 pg_stat_activity 慢查询"
  log "  2. 抓一批关键业务写入，确认序列、默认值、updated_at 行为正确"
  log "  3. 对比切换前后同一接口的 P99 延迟"
else
  log "门禁未通过：$FAIL 项 FAIL，$WARN 项 WARN。禁止切换。"
fi
log ""
log "记录已写入: $R"
[[ "$FAIL" -gt 0 ]] && exit 1 || exit 0
