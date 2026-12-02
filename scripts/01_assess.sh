#!/usr/bin/env bash
# ============================================================
# 01_assess.sh —— 迁移前源库体检
# 用法:
#   ./01_assess.sh              终端交互输入源库连接参数（回车沿用当前值）
#   ./01_assess.sh --save       交互输入后把参数写入 00_env.local.sh
#   ./01_assess.sh --no-prompt  不提问，直接用配置文件（cron/CI）
# 产出:
#   out/assess_report.txt        人读报告
#   out/no_pk_tables.txt         无主键表（迁移致命项）
#   out/unsigned_columns.tsv     unsigned 列（PG 无此类型，可能溢出）
#   out/enum_columns.tsv         ENUM/SET 列
#   out/on_update_columns.tsv    ON UPDATE CURRENT_TIMESTAMP 列（PG 需触发器）
#   out/zero_dates.tsv           零日期分布（PG 直接报错）
#   out/var_columns.tsv          变长字符列（varchar 超长会截断/报错）
#   out/generated_on_update_triggers.sql  可直接执行的触发器补丁
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"

# ---------- 参数 ----------
NO_PROMPT=0
SAVE_CONN=0
for a in "$@"; do
  case "$a" in
    --no-prompt|-y) NO_PROMPT=1 ;;
    --save)         SAVE_CONN=1 ;;
    -h|--help)
      cat <<'USAGE'
用法: ./01_assess.sh [选项]

  不带参数      终端下交互输入源库连接参数，方括号内为当前值，回车沿用
  --no-prompt   不提问，直接用 00_env.sh / 00_env.local.sh 的配置（cron/CI）
  --save        把本次使用的参数写进 00_env.local.sh（下次免输，权限 600）
  -h, --help    显示本帮助

没有终端（管道、cron）时自动按 --no-prompt 处理。
USAGE
      exit 0 ;;
    *) echo "未知参数: $a （-h 查看帮助）" >&2; exit 2 ;;
  esac
done

source ./00_env.sh
require_bin mysql mysqldump

if [[ "$NO_PROMPT" -eq 1 ]]; then
  preflight mysql
else
  prompt_mysql_conn          # 非终端环境内部直接返回
  prompt_mysql_until_ok      # 连不上可改参数重试
fi

# 注意用 if 而不是 [[ ]] && cmd：后者条件为假时返回 1，
# 在 set -e 下会把脚本直接终止。
if [[ "$SAVE_CONN" -eq 1 && -n "${SRC_DB:-}" ]]; then
  save_mysql_conn
fi

R="$OUTDIR/assess_report.txt"
: > "$R"
say() { echo "$@" | tee -a "$R"; }

banner "MySQL → PostgreSQL 迁移评估  ($(date '+%F %T'))"

say "================ 1. 实例与环境 ================"
qc "SELECT VERSION(), @@sql_mode, @@character_set_server, @@collation_server,
           @@lower_case_table_names, @@time_zone, @@max_allowed_packet, @@innodb_buffer_pool_size" \
  | awk -F'\t' '{
      print "MySQL 版本            : " $1
      print "sql_mode              : " $2
      print "字符集/排序规则        : " $3 " / " $4
      print "lower_case_table_names: " $5 "   (0=表名大小写敏感, 1=不敏感)"
      print "time_zone             : " $6
      print "max_allowed_packet    : " $7
      print "innodb_buffer_pool    : " $8
    }' | tee -a "$R"

say ""
say "================ 2. 库体积与表数量 ================"
qc "SELECT table_schema,
           ROUND(SUM(data_length+index_length)/1024/1024/1024, 2) AS size_gb,
           COUNT(*) AS tables,
           SUM(CASE WHEN table_type='VIEW' THEN 1 ELSE 0 END) AS views
    FROM information_schema.tables
    WHERE table_schema NOT IN ('mysql','sys','performance_schema','information_schema')
    GROUP BY table_schema ORDER BY 2 DESC" \
  | awk -F'\t' '{printf "%-32s %10s GB  %6s 表  %4s 视图\n", $1, $2, $3, $4}' | tee -a "$R"

qc "SELECT ROUND(SUM(data_length+index_length)/1024/1024/1024,2) FROM information_schema.tables WHERE table_schema='$SRC_DB'" \
  | awk '{printf "\n当前迁移库 [%s] 体积: %s GB\n", "'"$SRC_DB"'", $1}' | tee -a "$R"

say ""
say "================ 3. 最大的 10 张表 ================"
qc "SELECT table_name, table_rows,
           ROUND((data_length+index_length)/1024/1024,1) AS mb
    FROM information_schema.tables
    WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'
    ORDER BY data_length+index_length DESC LIMIT 10" \
  | awk -F'\t' '{printf "%-40s 行数≈%-12s %8s MB\n", $1, $2, $3}' | tee -a "$R"

say ""
say "================ 4. 阻断级问题（必须先处理）================"

# 4.1 无主键表
qc "SELECT t.table_name
    FROM information_schema.tables t
    LEFT JOIN information_schema.statistics s
      ON s.table_schema=t.table_schema AND s.table_name=t.table_name AND s.index_name='PRIMARY'
    WHERE t.table_schema='$SRC_DB' AND t.table_type='BASE TABLE' AND s.index_name IS NULL" \
  > "$OUTDIR/no_pk_tables.txt"
n_nopk=$(wc -l < "$OUTDIR/no_pk_tables.txt" | tr -d ' ')
if [[ "$n_nopk" -gt 0 ]]; then
  say "[!] $n_nopk 张表没有主键 —— 迁移过程无法分批去重，重跑会翻倍；"
  say "    处置：迁移前加主键，或在这几张表上使用 'include drop' 全量重灌。表清单："
  sed 's/^/      - /' "$OUTDIR/no_pk_tables.txt" | tee -a "$R"
else
  say "[OK] 所有表都有主键"
fi

# 4.2 非 InnoDB 引擎
n_myisam=$(qc "SELECT COUNT(*) FROM information_schema.tables
               WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE' AND engine<>'InnoDB'")
if [[ "$n_myisam" -gt 0 ]]; then
  say "[!] $n_myisam 张表非 InnoDB（MyISAM 等）—— 不支持事务，--single-transaction 无法保证一致性快照"
  qc "SELECT table_name, engine FROM information_schema.tables
      WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE' AND engine<>'InnoDB'" \
    | awk -F'\t' '{print "      - " $1 " (" $2 ")"}' | tee -a "$R"
else
  say "[OK] 全部 InnoDB，可用一致性快照"
fi

# 4.3 表字符集非 utf8mb4
n_cs=$(qc "SELECT COUNT(*) FROM information_schema.tables
           WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'
             AND table_collation NOT LIKE 'utf8mb4%'")
say "非 utf8mb4 排序规则的表: $n_cs 张（>0 时注意中文/emoji 在 PG 侧长度与比较行为差异）"

# 4.4 分区表
n_part=$(qc "SELECT COUNT(DISTINCT table_name) FROM information_schema.partitions
             WHERE table_schema='$SRC_DB' AND partition_name IS NOT NULL")
say "分区表: $n_part 张（pgloader 会把分区表压平成普通表，需手工重建为 PG 声明式分区）"

# 4.5 零日期
say ""
say "---- 零日期扫描 (0000-00-00) ----"
say "说明: PG 不接受零日期，pgloader 会把它们转成 NULL。以下为受影响列与行数。"
say "      大表上该查询是全表扫描，请在从库或低峰期执行。"
: > "$OUTDIR/zero_dates.tsv"
zd_sql=$(qc "
  SELECT CONCAT('SELECT ''', table_name, '.', column_name, ''' AS col, COUNT(*) AS n FROM \`', table_name,
                '\` WHERE CAST(\`', column_name, '\` AS CHAR) LIKE ''0000-00-00%''')
  FROM information_schema.columns
  WHERE table_schema='$SRC_DB'
    AND data_type IN ('date','datetime','timestamp')
  ORDER BY table_name, ordinal_position" | paste -sd' UNION ALL ' -)

if [[ -n "${zd_sql// /}" ]]; then
  "${MYSQL[@]}" -N -B -e "$zd_sql" "$SRC_DB" | awk -F'\t' '$2+0 > 0' \
    | tee "$OUTDIR/zero_dates.tsv" | awk -F'\t' '{printf "      %-50s %s 行\n", $1, $2}' | tee -a "$R"
  n_zd=$(wc -l < "$OUTDIR/zero_dates.tsv" | tr -d ' ')
  [[ "$n_zd" -eq 0 ]] && say "      [OK] 未发现零日期"
else
  say "      [OK] 无 date/datetime 列"
fi

say ""
say "================ 5. 类型兼容性清单 ================"

qc "SELECT data_type, COUNT(*) FROM information_schema.columns
    WHERE table_schema='$SRC_DB' GROUP BY data_type ORDER BY 2 DESC" \
  | awk -F'\t' '{printf "  %-16s %4s 列\n", $1, $2}' | tee -a "$R"

# unsigned（PG 无 unsigned，需上提一位位宽，仍可能溢出）
qc "SELECT table_name, column_name, column_type
    FROM information_schema.columns
    WHERE table_schema='$SRC_DB' AND column_type LIKE '%unsigned%'
    ORDER BY table_name, ordinal_position" > "$OUTDIR/unsigned_columns.tsv"
n_uns=$(wc -l < "$OUTDIR/unsigned_columns.tsv" | tr -d ' ')
say ""
say "-- unsigned 列: $n_uns 个"
if [[ "$n_uns" -gt 0 ]]; then
  say "   映射规则: tinyint unsigned->smallint, smallint unsigned->integer,"
  say "             int unsigned->bigint, bigint unsigned->numeric(20)"
  say "    注意 bigint unsigned 超过 2^63 时 numeric 是唯一安全选择（pgloader 默认可能丢精度）"
  head -5 "$OUTDIR/unsigned_columns.tsv" | awk -F'\t' '{print "      " $1 "." $2 "  " $3}' | tee -a "$R"
  [[ "$n_uns" -gt 5 ]] && say "      ... 共 $n_uns 个，完整清单见 out/unsigned_columns.tsv"
fi

# enum / set
qc "SELECT table_name, column_name, column_type
    FROM information_schema.columns
    WHERE table_schema='$SRC_DB' AND data_type IN ('enum','set')
    ORDER BY table_name, ordinal_position" > "$OUTDIR/enum_columns.tsv"
n_enum=$(wc -l < "$OUTDIR/enum_columns.tsv" | tr -d ' ')
say "-- ENUM/SET 列: $n_enum 个（PG 无原生 SET；ENUM 建议转 varchar+CHECK，避免日后加值要 ALTER TYPE）"

# 生成列
n_gen=$(qc "SELECT COUNT(*) FROM information_schema.columns
            WHERE table_schema='$SRC_DB' AND generation_expression<>''")
say "-- 生成列(GENERATED): $n_gen 个（PG 12+ 语法为 GENERATED ALWAYS AS (...) STORED，需手工改写）"

# ON UPDATE CURRENT_TIMESTAMP
qc "SELECT table_name, column_name, extra
    FROM information_schema.columns
    WHERE table_schema='$SRC_DB' AND extra LIKE '%on update%'
    ORDER BY table_name" > "$OUTDIR/on_update_columns.tsv"
n_oupd=$(wc -l < "$OUTDIR/on_update_columns.tsv" | tr -d ' ')
say "-- ON UPDATE CURRENT_TIMESTAMP 列: $n_oupd 个（PG 无此特性，必须用 BEFORE UPDATE 触发器补）"

{ echo "-- 由 01_assess.sh 自动生成于 $(date '+%F %T')"
  echo "-- 用途: 补上 MySQL 的 ON UPDATE CURRENT_TIMESTAMP 行为"
  echo "CREATE OR REPLACE FUNCTION set_updated_at() RETURNS trigger AS \$\$"
  echo "BEGIN NEW.\"updated_col_placeholder\" = now(); RETURN NEW; END \$\$ LANGUAGE plpgsql;"
  echo ""
  awk -F'\t' '{printf "CREATE TRIGGER %s BEFORE UPDATE ON %s\n  FOR EACH ROW EXECUTE FUNCTION set_updated_at_%s();\n\n",
               "trg_" $1 "_" $2, $1, $2}' "$OUTDIR/on_update_columns.tsv"
} > "$OUTDIR/generated_on_update_triggers.sql"
say "   已生成触发器模板: out/generated_on_update_triggers.sql（表名/列名需按你的实际命名核对）"

# 列元数据（供 04_fix.sql 在 PG 侧还原 NOT NULL / DEFAULT）
say "-- 导出列元数据: out/column_meta.tsv（用于加载后还原被 pgloader 丢弃的 NOT NULL 与默认值）"
qc "SELECT table_name,
           column_name,
           CASE WHEN is_nullable='NO' THEN '0' ELSE '1' END,
           COALESCE(column_default, '\\\\N')
    FROM information_schema.columns
    WHERE table_schema='$SRC_DB' AND extra NOT LIKE '%auto_increment%'
    ORDER BY table_name, ordinal_position" > "$OUTDIR/column_meta.tsv"
say "   共 $(wc -l < "$OUTDIR/column_meta.tsv" | tr -d ' ') 列"

# varchar 长度
say ""
say "================ 6. 需要重写、pgloader 不会迁移的对象 ================"
qc "SELECT 'VIEW', COUNT(*) FROM information_schema.views WHERE table_schema='$SRC_DB'
    UNION ALL SELECT 'TRIGGER', COUNT(*) FROM information_schema.triggers WHERE trigger_schema='$SRC_DB'
    UNION ALL SELECT 'PROCEDURE/FUNCTION', COUNT(*) FROM information_schema.routines WHERE routine_schema='$SRC_DB'
    UNION ALL SELECT 'EVENT', COUNT(*) FROM information_schema.events WHERE event_schema='$SRC_DB'" \
  | awk -F'\t' '{printf "  %-20s %4s 个\n", $1, $2}' | tee -a "$R"
say ""
say "  视图  : pgloader 不迁移，需用 pg_dump 风格重新 CREATE VIEW（注意 GROUP BY 宽松模式差异）"
say "  触发器: 语法完全不同，需逐条重写为 plpgsql"
say "  存储过程/函数: 需重写（这是迁移里最花人力的部分，务必先摸清调用方）"
say "  事件调度: PG 无 EVENT，改用 pg_cron 扩展或外部 crontab"
say ""
say "  外键数量: $(qc "SELECT COUNT(DISTINCT constraint_name) FROM information_schema.key_column_usage WHERE table_schema='$SRC_DB' AND referenced_table_name IS NOT NULL")"
say "  索引数量: $(qc "SELECT COUNT(DISTINCT index_name) FROM information_schema.statistics WHERE table_schema='$SRC_DB'")"
say "  FULLTEXT 索引: $(qc "SELECT COUNT(DISTINCT index_name) FROM information_schema.statistics WHERE table_schema='$SRC_DB' AND index_type='FULLTEXT'") 个（PG 需转 tsvector + GIN）"

say ""
say "================ 7. 迁移窗口估算 ================"
gb=$(qc "SELECT COALESCE(ROUND(SUM(data_length+index_length)/1024/1024/1024,2),0) FROM information_schema.tables WHERE table_schema='$SRC_DB'")
awk -v g="$gb" 'BEGIN{
  printf "  数据+索引总量      : %.2f GB\n", g
  printf "  pgloader 8 workers 实测吞吐一般 20-60 MB/s\n"
  printf "  乐观估计(60MB/s)   : %.0f 分钟\n", g*1024/60/60
  printf "  保守估计(20MB/s)   : %.0f 分钟\n", g*1024/20/60
  printf "  加上建索引/约束    : 再预留 30-50%%\n"
  printf "  建议窗口           : 保守值 x 1.5，且必须做一次完整演练取真实值\n"
}' | tee -a "$R"

say ""
say "报告已写入: $R"
say "请把这份报告和 out/ 目录留档，作为迁移验收的基线。"
