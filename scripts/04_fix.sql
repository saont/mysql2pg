-- ============================================================
-- 04_fix.sql —— 加载后修正（pgloader 之后必须跑）
--
-- 不要直接 psql -f，请用: ./04_fix.sh
-- （它负责注入 WORKDIR 路径，并把输出同时写进日志）
--
-- 做的事：
--   1. ANALYZE 统计信息
--   2. 修正所有序列到 max(id)+1      ← 不修，下次 INSERT 必然主键冲突
--   3. 还原被 pgloader 丢弃的 NOT NULL
--   4. 还原安全的列默认值（其余只报告，人工确认）
--   5. 用触发器补 ON UPDATE CURRENT_TIMESTAMP
--   6. 大小写不敏感比较兼容（citext / lower 唯一索引）
--   7. 体检：无主键表、缺外键、未建索引
-- ============================================================
\set ON_ERROR_STOP off
\timing on

\echo ''
\echo '=========== 1. ANALYZE ==========='
ANALYZE;

\echo ''
\echo '=========== 2. 序列修正 ==========='
DO $$
DECLARE
  r      record;
  mx     numeric;
  fixed  int := 0;
BEGIN
  FOR r IN
    SELECT c.table_schema,
           c.table_name,
           c.column_name,
           pg_get_serial_sequence(format('%I.%I', c.table_schema, c.table_name), c.column_name) AS seq
      FROM information_schema.columns c
     WHERE c.table_schema = 'public'
  LOOP
    CONTINUE WHEN r.seq IS NULL;

    EXECUTE format('SELECT COALESCE(max(%I), 0) FROM %I.%I',
                   r.column_name, r.table_schema, r.table_name)
       INTO mx;

    IF mx = 0 THEN
      -- 空表：下一个值从 1 开始
      PERFORM setval(r.seq::regclass, 1, false);
    ELSE
      PERFORM setval(r.seq::regclass, mx::bigint, true);
    END IF;

    fixed := fixed + 1;
    RAISE NOTICE '  % . %  ->  %  (max=%)', r.table_name, r.column_name, r.seq, mx;
  END LOOP;

  RAISE NOTICE '共修正 % 个序列', fixed;
END $$;

-- 立刻验证：任何序列落后于 max(id) 都会被列出来，正常应为 0 行
\echo '---- 序列落后检查（应为 0 行）----'
WITH cols AS (
  SELECT c.table_schema, c.table_name, c.column_name,
         pg_get_serial_sequence(format('%I.%I', c.table_schema, c.table_name), c.column_name) AS seq
    FROM information_schema.columns c
   WHERE c.table_schema = 'public'
),
stat AS (
  SELECT cols.*,
         (xpath('/row/max/text()',
                query_to_xml(format('SELECT max(%I) AS max FROM %I.%I',
                                    column_name, table_schema, table_name),
                             true, true, '')))[1]::text::bigint AS max_id
    FROM cols
   WHERE seq IS NOT NULL
)
SELECT s.table_name,
       s.column_name,
       s.seq,
       s.max_id,
       pg_sequence_last_value(s.seq::regclass) AS seq_last
  FROM stat s
 WHERE COALESCE(pg_sequence_last_value(s.seq::regclass), 0) < COALESCE(s.max_id, 0);


\echo ''
\echo '=========== 3. 还原 NOT NULL ==========='
-- 数据来自 01_assess.sh 导出的 MySQL 元数据
DROP TABLE IF EXISTS _colmeta;
CREATE TEMP TABLE _colmeta (tbl text, col text, nullable text, dflt text);
\copy _colmeta FROM '__WORKDIR__/out/column_meta.tsv' WITH (FORMAT text)

DO $$
DECLARE
  r record;
  ok int := 0;
  bad text[] := '{}';
BEGIN
  FOR r IN SELECT * FROM _colmeta WHERE nullable = '0' LOOP
    BEGIN
      EXECUTE format('ALTER TABLE public.%I ALTER COLUMN %I SET NOT NULL', r.tbl, r.col);
      ok := ok + 1;
    EXCEPTION WHEN not_null_violation THEN
      bad := bad || (r.tbl || '.' || r.col);
    WHEN undefined_table OR undefined_column THEN
      bad := bad || (r.tbl || '.' || r.col || '(不存在)');
    END;
  END LOOP;

  RAISE NOTICE '已设置 NOT NULL: % 列', ok;
  IF array_length(bad, 1) > 0 THEN
    RAISE WARNING '以下列存在 NULL 数据，无法设 NOT NULL（多半是零日期被转成 NULL）: %', bad;
    RAISE WARNING '处置：要么在源库清洗零日期，要么把这几个列保留为可空并在应用层兜底。';
  END IF;
END $$;


\echo ''
\echo '=========== 4. 还原默认值（仅白名单）==========='
DO $$
DECLARE
  r record;
  ok int := 0;
BEGIN
  FOR r IN SELECT * FROM _colmeta WHERE dflt IS NOT NULL AND dflt <> '' LOOP
    -- 只自动处理这几种安全形式，其余留给人工：
    --   数字 / '字符串' / CURRENT_TIMESTAMP / CURRENT_TIMESTAMP(n) / now()
    CONTINUE WHEN r.dflt !~ '^(-?[0-9]+(\.[0-9]+)?|''.*''|CURRENT_TIMESTAMP(\([0-9]{1,6}\))?|now\(\)|NULL)$';
    BEGIN
      EXECUTE format('ALTER TABLE public.%I ALTER COLUMN %I SET DEFAULT %s',
                     r.tbl, r.col,
                     CASE WHEN r.dflt = 'NULL' THEN 'NULL' ELSE r.dflt END);
      ok := ok + 1;
    EXCEPTION WHEN others THEN
      RAISE NOTICE '  跳过 %.% 默认值 [%]: %', r.tbl, r.col, r.dflt, SQLERRM;
    END;
  END LOOP;
  RAISE NOTICE '已还原默认值: % 列', ok;
END $$;

\echo '---- 未能自动还原的默认值（需人工确认）----'
SELECT tbl, col, dflt
  FROM _colmeta
 WHERE dflt IS NOT NULL AND dflt <> ''
   AND dflt !~ '^(-?[0-9]+(\.[0-9]+)?|''.*''|CURRENT_TIMESTAMP(\([0-9]{1,6}\))?|now\(\)|NULL)$'
 ORDER BY tbl, col;


\echo ''
\echo '=========== 5. ON UPDATE CURRENT_TIMESTAMP 触发器 ==========='
DROP TABLE IF EXISTS _oupd;
CREATE TEMP TABLE _oupd (tbl text, col text, extra text);
\copy _oupd FROM '__WORKDIR__/out/on_update_columns.tsv' WITH (FORMAT text)

DO $$
DECLARE
  rt record;
  rc record;
  body text;
  fname text;
  tname text;
  cnt int := 0;
BEGIN
  FOR rt IN SELECT DISTINCT tbl FROM _oupd LOOP
    fname := 'fn_touch_' || rt.tbl;
    tname := 'trg_touch_' || rt.tbl;
    body  := '';

    FOR rc IN SELECT col FROM _oupd WHERE tbl = rt.tbl ORDER BY col LOOP
      body := body || format('  NEW.%I := now();', rc.col) || chr(10);
    END LOOP;

    EXECUTE format($f$
      CREATE OR REPLACE FUNCTION public.%I() RETURNS trigger
      LANGUAGE plpgsql AS $body$
      BEGIN
%s        RETURN NEW;
      END;
      $body$;
    $f$, fname, body);

    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', tname, rt.tbl);
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON public.%I
                    FOR EACH ROW EXECUTE FUNCTION public.%I()', tname, rt.tbl, fname);
    cnt := cnt + 1;
    RAISE NOTICE '  触发器就位: %', rt.tbl;
  END LOOP;
  RAISE NOTICE '共创建 % 个 updated_at 触发器', cnt;
END $$;

-- 注意行为差异：MySQL 只在「其他列有变化」时刷新该列，且显式赋值会覆盖自动值；
-- 这里的触发器是无条件覆盖。若业务依赖「显式指定 updated_at 不被覆盖」，
-- 请把函数体改成 UPDATE 时比较 OLD/NEW 其他字段。详见 docs/差异对照表.md。


\echo ''
\echo '=========== 6. 大小写不敏感比较 ==========='
-- MySQL 默认 *_ci 排序规则，'Admin' 与 'admin' 视为相等；
-- PG 默认大小写敏感，唯一索引会放行两条只差大小写的记录。
-- 两种处理方式，按业务选一种：
CREATE EXTENSION IF NOT EXISTS citext;

\echo '方式一（推荐）：把需要 ci 语义的列改成 citext，业务 SQL 不用动'
\echo '  ALTER TABLE public.users ALTER COLUMN email TYPE citext;'
\echo '方式二：保留 varchar，用函数唯一索引'
\echo '  CREATE UNIQUE INDEX IF NOT EXISTS uk_users_email_ci ON public.users (lower(email));'
\echo ''
\echo '候选列（列名含 email/name/username/code/account 等，需人工确认）：'
SELECT c.table_name, c.column_name, c.data_type
  FROM information_schema.columns c
 WHERE c.table_schema = 'public'
   AND c.data_type IN ('character varying','text','character')
   AND c.column_name ~* '(email|name|username|account|login|code|slug)'
 ORDER BY 1, 2;


\echo ''
\echo '=========== 7. 体检 ==========='
\echo '---- 7.1 PG 侧无主键表（应为空）----'
SELECT n.nspname AS schema,
       c.relname AS table
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relkind = 'r'
   AND n.nspname = 'public'
   AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisprimary)
 ORDER BY 2;

\echo '---- 7.2 表/索引/外键数量（与源库对比用）----'
SELECT
  (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE c.relkind='r' AND n.nspname='public')                AS tables,
  (SELECT count(*) FROM pg_indexes WHERE schemaname='public')  AS indexes,
  (SELECT count(*) FROM pg_constraint g JOIN pg_namespace n ON n.oid=g.connamespace
    WHERE g.contype='f' AND n.nspname='public')                AS foreign_keys,
  (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE c.relkind='v' AND n.nspname='public')                AS views;

\echo '---- 7.3 源库外键数 vs 目标库（源库数字见 01_assess.sh 报告）----'

\echo '---- 7.4 jsonb 列（考虑是否需要 GIN 索引）----'
SELECT table_name, column_name
  FROM information_schema.columns
 WHERE table_schema='public' AND data_type='jsonb'
 ORDER BY 1,2;

\echo ''
\echo '=========== 8. 表注释（pgloader 不迁移 COMMENT）==========='
\echo '源库注释不会自动过来。在 MySQL 上执行下面这条，输出即 PG 可执行的语句：'
-- SELECT CONCAT('COMMENT ON TABLE public.', table_name, ' IS ', QUOTE(table_comment), ';')
--   FROM information_schema.tables
--  WHERE table_schema = '<你的库名>' AND table_comment <> ''
--  UNION ALL
-- SELECT CONCAT('COMMENT ON COLUMN public.', table_name, '.', column_name,
--               ' IS ', QUOTE(column_comment), ';')
--   FROM information_schema.columns
--  WHERE table_schema = '<你的库名>' AND column_comment <> '';

\echo ''
\echo '修正完成。下一步: ./05_verify.sh'
