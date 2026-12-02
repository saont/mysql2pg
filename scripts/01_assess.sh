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
#   out/zd_candidates.tsv        全部日期列及所属表体积（分档依据）
#   out/zero_dates_big.sql       大表的零日期检查 SQL（未自动执行）
#   out/tinyint1_columns.tsv     tinyint(1) 列清单（pgloader 会转 boolean）
#   out/check_tinyint1.sql       逐列校验是否存在 0/1 之外的值
#   out/tinyint1_cast.txt        非布尔列的 CAST 覆盖片段，按需粘进 load 文件
#   out/var_columns.tsv          变长字符列（varchar 超长会截断/报错）
#   out/generated_on_update_triggers.sql  可直接执行的触发器补丁
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"

# ---------- 参数 ----------
NO_PROMPT=0
SAVE_CONN=0
ZD_DEEP=0
for a in "$@"; do
  case "$a" in
    --no-prompt|-y) NO_PROMPT=1 ;;
    --save)         SAVE_CONN=1 ;;
    --deep)         ZD_DEEP=1 ;;
    -h|--help)
      cat <<'USAGE'
用法: ./01_assess.sh [选项]

  不带参数      终端下交互输入源库连接参数，方括号内为当前值，回车沿用
  --no-prompt   不提问，直接用 00_env.sh / 00_env.local.sh 的配置（cron/CI）
  --save        把本次使用的参数写进 00_env.local.sh（下次免输，权限 600）
  --deep        零日期扫描覆盖全部表（含几十 GB 的大表，每列一次全表扫，很慢）
  -h, --help    显示本帮助

缺省只自动扫描 ≤2000MB 的表；大表的 SQL 生成在 out/zero_dates_big.sql，
可用 ZD_MAX_MB=500 调整阈值。没有终端（管道、cron）时自动按 --no-prompt 处理。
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
      print "字符集/排序规则(服务端默认): " $3 " / " $4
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

# 4.3 表字符集与排序规则
#
# 只看服务端的 character_set_server 会被带偏：它只是默认值，表上通常另写了
# COLLATE（GORM/建表脚本一般显式指定 utf8mb4）。真正影响行为的是表这一级。
say ""
say "---- 字符集与排序规则（表级实际值）----"
qc "SELECT table_collation, COUNT(*) FROM information_schema.tables
    WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'
    GROUP BY table_collation ORDER BY 2 DESC" \
  | awk -F'\t' '{printf "      %-26s %3s 张表\n", $1, $2}' | tee -a "$R"

n_cs=$(qc "SELECT COUNT(*) FROM information_schema.tables
           WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'
             AND table_collation NOT LIKE 'utf8mb4%'")
if [[ "${n_cs:-0}" -gt 0 ]]; then
  say "      [!] $n_cs 张表不是 utf8mb4：utf8mb3 存不了 emoji，迁到 PG 后列宽语义也会变"
else
  say "      [OK] 全部 utf8mb4，中文/emoji 无截断风险"
fi
# _ci = case insensitive，_ai = accent insensitive；_bin = 按码点比较。
# 只有 _ci/_ai_ci 会在 PG 里改变等值语义；_bin 反而与 PG 一致，但 ORDER BY
# 的顺序仍可能变（PG 默认库常用 en_US.UTF-8，按语言规则排序而非码点序）。
COLL=$(qc "SELECT table_collation FROM information_schema.tables
           WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'
           GROUP BY table_collation ORDER BY COUNT(*) DESC LIMIT 1" | head -1 | cut -f1)
n_coll=$(qc "SELECT COUNT(DISTINCT table_collation) FROM information_schema.tables
             WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE'")
if [[ "${n_coll:-0}" -gt 1 ]]; then
  say "      [!] 表级排序规则不统一（$n_coll 种），上面分布为准，混用会让 JOIN 比较报错"
fi
case "${COLL:-}" in
  *_bin)
    say "      [OK] 主排序规则 $COLL 按字节/码点比较，与 PG 的精确比较语义一致："
    say "          WHERE email='A@B.com' 两边都不会命中 a@b.com，不需要 lower() 索引或 citext。"
    say "      [!] 但 ORDER BY 的顺序会变：PG 库默认 en_US.UTF-8 按语言规则排序，"
    say "          大小写混排、标点权重都与码点序不同。若应用按名称排序并做游标翻页，"
    say "          顺序变化会导致翻页丢行或重复。建库时对齐成码点序最稳："
    say "          createdb -E UTF8 -T template0 --locale=C.UTF-8 appdb"
    say "          （或 LC_COLLATE 'C' LC_CTYPE 'en_US.UTF-8'，排序效果等价、大小写折叠更好）"
    say "          若已经建成 en_US.UTF-8，排序就与源库不同，翻页类查询要复核。"
    say "          注: MySQL 的 _bin 是 PAD SPACE（'a'='a ' 为真），PG 为假，"
    say "              若唯一索引依赖尾随空格去重，迁完会出现原本冲突的两行都存下来。"
    ;;
  *_ci|*_ai_ci)
    say "      [!] 排序规则是 _ci/_ai_ci（大小写、重音不敏感），PG 的 text 比较是敏感的："
    say "          WHERE email='A@B.com' 在 MySQL 能命中 a@b.com，在 PG 命中不了。"
    say "          对策：对这类列建 lower() 唯一索引，或启用 citext 扩展改列类型。"
    ;;
  *)
    [[ -n "${COLL:-}" ]] && say "      [i] 主排序规则 $COLL，PG 侧比较行为需按此核对"
    ;;
esac

# 4.4 分区表
n_part=$(qc "SELECT COUNT(DISTINCT table_name) FROM information_schema.partitions
             WHERE table_schema='$SRC_DB' AND partition_name IS NOT NULL")
say "分区表: ${n_part:-0} 张（pgloader 会把分区表压平成普通表，需手工重建为 PG 声明式分区）"

# 4.5 零日期
#
# 这里有两个必须控住的成本：
#   1. 拼接：paste -d 的分隔符是"字符列表"而不是整串，paste -d' UNION ALL '
#      会按 空格/U/N/I/O/N 轮换，拼出 "'...'USELECT '...'" 这种语法错误。
#      用 awk 显式拼，一次到位。
#   2. 扫描：每个候选列都要全表扫一遍，几十个列在 30GB 库上就是几十次全表扫描。
#      所以按表体积切两档：小表当场扫，大表只生成 SQL 让你自己挑时间跑。
ZD_MAX_MB="${ZD_MAX_MB:-2000}"      # 超过该体积的表不自动扫
ZD_DEEP="${ZD_DEEP:-0}"             # 1 = 全量扫（--deep）
[[ "$ZD_DEEP" -eq 1 ]] && ZD_MAX_MB=999999999

say ""
say "---- 零日期扫描 (0000-00-00) ----"
say "说明: PG 不接受零日期，pgloader 会把它们转成 NULL —— 不阻断迁移，但会改变数据语义。"
: > "$OUTDIR/zero_dates.tsv"
: > "$OUTDIR/zero_dates_big.sql"

# 一次取出所有候选列，连带所属表的体积，用于分档
qc "SELECT c.table_name, c.column_name,
           ROUND((COALESCE(t.data_length,0)+COALESCE(t.index_length,0))/1024/1024) AS mb,
           CONCAT('SELECT ''', c.table_name, '.', c.column_name,
                  ''' AS col, COUNT(*) AS n FROM \`', c.table_name,
                  '\` WHERE CAST(\`', c.column_name, '\` AS CHAR) LIKE ''0000-00-00%''')
    FROM information_schema.columns c
    JOIN information_schema.tables  t
      ON t.table_schema = c.table_schema AND t.table_name = c.table_name
    WHERE c.table_schema='$SRC_DB'
      AND c.data_type IN ('date','datetime','timestamp')
    ORDER BY (COALESCE(t.data_length,0)+COALESCE(t.index_length,0)) DESC,
             c.table_name, c.ordinal_position" > "$OUTDIR/zd_candidates.tsv"

if [[ ! -s "$OUTDIR/zd_candidates.tsv" ]]; then
  say "      [OK] 无 date/datetime 列"
else
  ZD_SMALL_SQL="$WORKDIR/zd_small.sql"
  awk -F'\t' -v max="$ZD_MAX_MB" -v sfile="$ZD_SMALL_SQL" -v bfile="$OUTDIR/zero_dates_big.sql" '
    {
      if ($3 + 0 <= max) { if (s != "") s = s " UNION ALL "; s = s $4; ns++ }
      else               { print $4 > bfile; nb++ }
    }
    END { printf "%s", s > sfile; printf "%d %d\n", ns + 0, nb + 0 }
  ' "$OUTDIR/zd_candidates.tsv" > "$WORKDIR/zd_cnt"
  read -r n_zd_small n_zd_big < "$WORKDIR/zd_cnt"

  if [[ "$n_zd_small" -gt 0 ]]; then
    if [[ "$ZD_DEEP" -eq 1 ]]; then
      say "      扫描全部 $n_zd_small 个列（--deep）..."
    else
      say "      扫描 $n_zd_small 个列（所在表 ≤ ${ZD_MAX_MB}MB）..."
    fi
    "${MYSQL[@]}" -N -B -e "$(cat "$ZD_SMALL_SQL")" "$SRC_DB" | awk -F'\t' '$2+0 > 0' \
      | tee "$OUTDIR/zero_dates.tsv" | awk -F'\t' '{printf "      %-50s %s 行\n", $1, $2}' | tee -a "$R"
    n_zd=$(wc -l < "$OUTDIR/zero_dates.tsv" | tr -d ' ')
    [[ "$n_zd" -eq 0 ]] && say "      [OK] 已扫描的列未发现零日期"
  fi

  if [[ "$n_zd_big" -gt 0 ]]; then
    say ""
    say "      [!] 另有 $n_zd_big 个列位于 >${ZD_MAX_MB}MB 的表，未自动扫描（每列都要全表扫一遍）"
    say "          SQL 已生成: out/zero_dates_big.sql，挑低峰期/从库执行："
    say "            mysql --defaults-extra-file=$MYCNF -N -B $SRC_DB \\"
    say "              < $OUTDIR/zero_dates_big.sql | awk -F'\t' '\$2+0>0'"
    say "          或重跑本脚本加 --deep（全量扫，慢）"
  fi
fi

# 4.6 tinyint(1) —— pgloader 会把它当布尔
#
# pgloader 默认规则里有 `type tinyint to boolean when (= 1 precision)`，
# 即 tinyint(1) 一律转 boolean。但 MySQL 里 tinyint(1) 既可能是布尔，
# 也可能是状态/类型（0/1/2/3），后者会让加载直接报
# invalid input syntax for type boolean。
# 这里只出清单和校验 SQL，不自动扫 —— 又是每列一次全表扫描，理由同上。
say ""
say "---- tinyint(1) 布尔映射 ----"
say "说明: pgloader 把 tinyint(1) 转成 boolean，只容得下 0/1；"
say "      若该列实际有 0/1/2/3（状态、类型），加载会失败，需显式 CAST 成 smallint。"
qc "SELECT c.table_name, c.column_name,
           ROUND((t.data_length + t.index_length) / 1024 / 1024) AS mb
      FROM information_schema.columns c
      JOIN information_schema.tables  t
        ON t.table_schema = c.table_schema AND t.table_name = c.table_name
     WHERE c.table_schema='$SRC_DB'
       AND c.data_type='tinyint' AND c.column_type LIKE 'tinyint(1)%'
     ORDER BY mb DESC, c.table_name, c.ordinal_position" > "$OUTDIR/tinyint1_columns.tsv"
n_t1=$(wc -l < "$OUTDIR/tinyint1_columns.tsv" | tr -d ' ')

if [[ "$n_t1" -eq 0 ]]; then
  say "      [OK] 无 tinyint(1) 列，不存在布尔误判"
else
  say "      发现 $n_t1 个 tinyint(1) 列: out/tinyint1_columns.tsv"
  awk -F'\t' '{printf "SELECT \047%s.%s\047 AS col, SUM(CASE WHEN `%s` NOT IN (0,1) THEN 1 ELSE 0 END) AS bad, MAX(`%s`) AS mx FROM `%s`;\n", $1, $2, $2, $2, $1}' \
    "$OUTDIR/tinyint1_columns.tsv" > "$OUTDIR/check_tinyint1.sql"
  # 全部注释掉：整份粘进 CAST 段是无操作，只有确认 bad>0 的行才手工放开。
  # 全放开会把真布尔列写成 smallint，应用侧读写直接类型不匹配。
  awk -F'\t' '{a[n++] = $1 "." $2; mb[n-1] = $3}
    END {
      print "-- tinyint(1) -> smallint 候选清单（全部注释，只放开校验 bad>0 的行）"
      print "-- 1) 跑校验: mysql --defaults-extra-file=<my.cnf> -N -B <db> < out/check_tinyint1.sql | awk -F\"\\t\" \047$2+0>0\047"
      print "-- 2) 只把 bad>0 的行取消注释，粘到 pgloader/mysql2pg.load 的 CAST 段末尾"
      print "-- 3) bad=0 的是真布尔，保持 boolean —— 放开成 smallint 会让应用读写失败"
      print "-- 4) 只放开一行且位于 CAST 段末尾时，删掉行尾逗号"
      print "--"
      for (i = 0; i < n; i++)
        printf "--      column %s to smallint%s   -- %sMB\n", a[i], (i < n - 1 ? "," : ""), mb[i]
    }' "$OUTDIR/tinyint1_columns.tsv" > "$OUTDIR/tinyint1_cast.txt"
  # 大表上的列要单独提示成本，别默认去全表扫
  big_t1=$(awk -F'\t' '$3+0 > 2000' "$OUTDIR/tinyint1_columns.tsv" | wc -l | tr -d ' ')
  say "      逐列校验 SQL: out/check_tinyint1.sql（bad > 0 的列不能转 boolean）"
  say "        mysql --defaults-extra-file=$MYCNF -N -B $SRC_DB \\"
  say "          < $OUTDIR/check_tinyint1.sql | awk -F'\t' '\$2+0>0'"
  if [[ "${big_t1:-0}" -gt 0 ]]; then
    say "      [!] 其中 $big_t1 个列在 >2000MB 的表上，校验 SQL 会各扫一遍全表"
    awk -F'\t' '$3+0 > 2000 {printf "          %s.%s  %sMB\n", $1, $2, $3}' \
      "$OUTDIR/tinyint1_columns.tsv" | head -6 | tee -a "$R"
  fi
  say "      候选 CAST 片段: out/tinyint1_cast.txt（默认全部注释，放开才生效）"
  say "      注意: 若全部 bad=0，说明这些是 GORM 的 bool 映射，让它转 boolean 即可，"
  say "            不要为了\"统一\"改成 smallint"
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
