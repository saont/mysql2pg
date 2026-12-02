# MySQL → PostgreSQL 迁移工具包

一套**可直接执行、可校验、可回滚**的迁移流程。默认按"停机窗口切换"设计，适用于 **1GB ~ 500GB** 的业务库。

> 如果业务不能停机，走 CDC 增量同步，见 `docs/回滚与验收.md` 第五节。

---

## 目录结构

```
mysql2pg/
├── README.md                       ← 你在这里
├── scripts/
│   ├── 00_env.sh                   唯一要改的文件（连接信息）
│   ├── 01_assess.sh                ① 源库体检 → 出报告 + 各类清单
│   ├── 02_dump.sh                  ② 全量备份（+ 可选分表 TSV）
│   ├── 03_load.sh                  ③ pgloader 加载（含 --dry-run）
│   ├── 04_fix.sh / 04_fix.sql      ④ 加载后修正（序列/NOT NULL/触发器）
│   ├── 05_verify.sh                ⑤ 双向数据校验
│   └── 06_cutover.sh               ⑥ 割接门禁
├── pgloader/
│   └── mysql2pg.load               类型映射与并发参数
├── docs/
│   ├── 差异对照表.md                类型/语法/行为差异 + 报错速查
│   └── 回滚与验收.md                时间轴/验收指标/回滚预案
└── work/                           运行时生成
    ├── dump/                       备份文件
    ├── out/                        报告与清单
    └── log/                        各步骤日志
```

---

## 快速开始

### 0. 前置

```bash
# 客户端（在能同时连通 MySQL 和 PG 的机器上，一般是跳板机）
mysql --version        # 建议与服务端大版本一致
psql --version         # 12+
pgloader --version     # 3.6.x

# Debian/Ubuntu
apt-get install -y mysql-client postgresql-client pgloader
```

> **Windows 用户**：脚本是 bash + mysql/psql 客户端。请在 WSL、Git Bash（需自行装 mysql/psql）或 Linux 跳板机上跑。生产迁移**强烈建议**在 Linux 跳板机执行，避免 GBK/UTF-8 编码问题。

### 1. 配置连接

**方式 A：交互输入（推荐，只覆盖源库）**

```bash
cd mysql2pg/scripts
chmod +x *.sh
./01_assess.sh
```

终端里会逐项问主机/端口/用户/密码/库名，方括号内是当前值，**回车沿用**，密码不回显。
连不上会打印诊断原因为什么（是授权 host 不匹配还是密码错），并允许改参数重试，不用退出重跑。

```
请输入源库 MySQL 连接参数（回车沿用方括号内的值）:
  主机 [127.0.0.1]: 10.0.0.11
  端口 [3306]:
  用户 [migrator]:
  密码（不回显，无密码直接回车）:
  库名 [appdb]:
  连接成功  migrator@10.0.0.11:3306/appdb
```

加上 `--save` 会把这次输入写进 `00_env.local.sh`（权限 600），下次免输：

```bash
./01_assess.sh --save
```

| 选项 | 作用 |
|---|---|
| 不带参数 | 交互输入；已有完整配置时只反问一次「直接使用？」 |
| `--save` | 把使用的参数写入 `00_env.local.sh`，后续脚本共用 |
| `--no-prompt` | 不提问，直接用配置文件（cron / CI / 管道场景） |
| `--deep` | 零日期扫描覆盖全部表，含几十 GB 的大表（每列一次全表扫，很慢） |
| `-h` | 帮助 |

> 没有终端（重定向、管道、cron）时自动按 `--no-prompt` 处理，不会卡在输入上。

**零日期扫描的分档策略**：库里每张 `date/datetime` 列都要单独全表扫一遍，
31GB 的库有几十个候选列，无脑全扫能把体检拖到几小时。所以默认只扫 **≤2000MB**
的表，更大的表把 SQL 生成到 `out/zero_dates_big.sql`，你自己挑低峰期或从库执行：

```bash
mysql --defaults-extra-file=work/.my.cnf -N -B <库名> \
  < work/out/zero_dates_big.sql | awk -F'\t' '$2+0>0'
```

阈值可调：`ZD_MAX_MB=500 ./01_assess.sh`；要一次扫完用 `--deep`。

**交互只问源库这一半** —— `02_dump`/`03_load`/`04_fix`/`05_verify`/`06_cutover` 还要连
PostgreSQL，那些参数仍从 `00_env.local.sh` 读。所以第一次用交互模式时，建议：

```bash
./01_assess.sh --save     # 源库参数落盘
vim 00_env.local.sh       # 再补 DST_HOST/DST_USER/DST_PASS/DST_DB 四行
```

**方式 B：手写配置文件**

```bash
cd mysql2pg/scripts
cp 00_env.sh 00_env.local.sh
vim 00_env.local.sh          # 只需改最上面两个区块的连接信息
```

`00_env.local.sh` 已在 `.gitignore` 中，可以放心写真实密码；`00_env.sh` 是纳入版本管理的默认值模板，不要往里填密码。

> **从旧版本升级时注意**：不要把旧的 `00_env.local.sh` 整份拷到新目录。它是旧版
> `00_env.sh` 的**完整拷贝**，末尾那段"加载本地覆盖"没有哨兵，放回去会重新触发
> 自递归段错误。正确做法是只写需要覆盖的变量：
>
> ```bash
> cat > 00_env.local.sh <<'EOF'
> SRC_HOST=10.0.0.11
> SRC_USER=migrator
> SRC_PASS='***'
> SRC_DB=appdb
> DST_HOST=10.0.0.12
> DST_USER=postgres
> DST_PASS='***'
> DST_DB=appdb
> EOF
> chmod 600 00_env.local.sh
> ```
>
> 因为 `00_env.sh` 里全是 `${VAR:-默认值}` 写法，没写的变量自动落回默认值。

### 2. 依次执行

```bash
chmod +x *.sh

./01_assess.sh               # ① 体检（交互输入连接参数）—— 先看报告，阻断级问题全关掉再往下走
./02_dump.sh                 # ② 备份（出事先能回原点）

# ③ 加载，两种开局，按「schema 由谁定义」选一种
./03_load.sh --dry-run       #    空跑，只验证连接和转换规则（两种开局都要先跑）
./03_load.sh --fresh         #  A. pgloader 自己建表（应用没有 PG schema 时）
./03_load.sh --data-only     #  B. 表由应用建好，只灌数据（推荐，见下方路径说明）

./04_fix.sh                  # ④ 序列修正 + NOT NULL 还原 + 触发器
./05_verify.sh               # ⑤ 校验，必须 0 张异常
./06_cutover.sh              # ⑥ 割接前的最后一道门禁
```

> `--data-only` 会先核对源库每张表在目标库是否都有对应，缺表会列出来让你确认；
> 目标 `public` 为空时直接拒绝执行，避免灌进一个不存在的 schema。

每一步都会把输出同时打到屏幕和 `work/log/`。**不要跳过 ①**，跳过等于把事故留到割接当天。

### 3. 最小验证（正式迁移前必做）

```bash
# 序列对不对：随便找个带自增的表，插一条看有没有主键冲突
psql -c "INSERT INTO <table> DEFAULT VALUES RETURNING id;"

# 时区对不对：写入一条带时间的记录，两端比对
# 大小写对不对：用 'Admin' 去查 'admin'，确认符合业务预期
```

---

## 三条技术路径，怎么选

| 路径 | 适用 | 优点 | 缺点 |
|---|---|---|---|
| **A. pgloader 建表 + 灌数据** | 应用没有 PG 迁移脚本，schema 只能靠猜 | 一条命令搞定，自动建表/索引/外键 | 类型由 pgloader 推断（`tinyint(1)`→`boolean`、`json`→`jsonb`）；视图/触发器/存储过程**完全不迁** |
| **B. 应用建表 + `--data-only`**（应用支持 PG 时首选） | Cloudreve v4、多数 Go/GORM 项目 | 类型由应用 migration 权威定义，提升版本时不会因 schema 不一致崩 | 要先让应用跑完一次 migration，列名/枚举要核对 |
| **C. DDL 手写 + `02_dump.sh --tsv` + COPY** | schema 复杂、要精细控制、要保留注释和分区 | 完全可控，出错能定位到行 | 工作量大，需要人写 DDL |
| **D. 托管服务**（阿里云 DTS / AWS DMS / 腾讯云 DTS） | 有预算、要求不停机、含增量 | 全量+增量一体，有可视化监控 | 收费；跨云/自建机房可能不适用 |

路径 B 的完整流程：

```bash
# 1. 空 PG 库，把应用指过去启动一次，让它跑完自带 migration
#    Cloudreve v4: CR_CONF_Database.Type=postgres  （配置文件或环境变量均可）
# 2. 把这份 schema 留档，它是后续所有问题的判据
pg_dump --schema-only -n public cloudreve_v4 > /tmp/pg_schema.sql
# 3. 清空业务数据（保留表结构），只灌数据
./03_load.sh --dry-run --data-only
./03_load.sh --data-only --extra-cast work/out/tinyint1_cast.txt
```

> 注意 `--data-only` **不会**关掉 CAST 规则：pgloader 仍按源列类型做转换。
> 所以应用定义成 `boolean` 的列要保住默认规则，定义成 `smallint`/`integer` 的列必须
> 显式 `column t.c to ...` 覆盖，否则会被按 `tinyint(1)` 转成布尔。

**实践建议**：先跑 A 的空跑（`--dry-run`），把 `04_fix.sql` 的 WARNING 和 `05_verify.sh` 的差异清单当成"还需要手工补什么"的待办列表；应用支持 PG 的话直接走 B。

> pgloader 自 2021 年后基本停更（原作者过世，社区维护）。功能稳定但**不要指望它修 bug**，卡住就转 C 或 D。

---

## PG 侧准备（别漏，会白跑一次）

```bash
# 1. 建库
#    -E UTF8 必须；排序规则决定 ORDER BY 的顺序，一旦建错只能重建库
#    源库是 utf8mb4_bin（Cloudreve / GORM 默认）→ 用 C.UTF-8（码点序，与 _bin 对齐）
#    源库是 _ci（大小写不敏感）→ 排序差异不影响查询，但等值比较会变敏感，见坑 4
createuser -P migrator
createdb -O migrator -E UTF8 -T template0 --locale=C.UTF-8 appdb

# 2. 认证（pg_hba.conf，放行迁移机和应用服务器网段）
#    host  appdb  migrator  10.0.0.0/24  scram-sha-256

# 3. PG 15+ 特殊：public schema 默认不再允许普通用户建表
psql -d appdb -c "GRANT CREATE, USAGE ON SCHEMA public TO migrator;"

# 4. 迁移期间提速（会话级，用完即弃；也可以直接改库级）
psql -d appdb <<'SQL'
ALTER DATABASE appdb SET maintenance_work_mem = '1GB';
ALTER DATABASE appdb SET work_mem = '64MB';
ALTER DATABASE appdb SET max_wal_size = '8GB';
ALTER DATABASE appdb SET synchronous_commit = 'off';   -- 迁完记得改回 on
SQL

# 5. 迁完要改回来
# ALTER DATABASE appdb SET synchronous_commit = 'on';
```

---

## 账号与授权（1045 的第一嫌疑）

MySQL 的账号是 `'用户'@'来源主机'`，两者必须**同时**匹配。报

```
ERROR 1045 (28000): Access denied for user 'migrator'@'172.18.0.1' (using password: YES)
```

时先看后半段那个 IP —— 它是**服务端看到的来源地址**，不是你 `SRC_HOST` 里填的地址。最常见的错配：

| 你的直觉 | 服务端实际看到 | 原因 |
|---|---|---|
| `127.0.0.1` / `localhost` | `172.18.0.1`（Docker 网桥网关） | MySQL 跑在容器里，端口映射后来源被 SNAT 成网关 |
| `localhost` | `10.0.0.5`（跳板机内网 IP） | 客户端与服务端不在同一台机器 |
| `172.17.x.x` | `172.18.0.1` | 机器上有多个 Docker 网络，连的不是你以为的那个 |

登录管理员账号核对：

```sql
SELECT user, host, plugin FROM mysql.user WHERE user='migrator';
-- 只有 localhost/127.0.0.1 而没有 '%' 或实际来源 IP → 必然 1045
SHOW GRANTS FOR 'migrator'@'%';
```

迁移账号按下面这套授权就够（覆盖 `01_assess` 的 `processlist`、`06_cutover` 的
`SHOW MASTER STATUS`、`02_dump --single-transaction --routines --triggers --events`）：

```sql
CREATE USER 'migrator'@'%' IDENTIFIED WITH mysql_native_password BY '<密码>';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, PROCESS, RELOAD,
      REPLICATION CLIENT ON `appdb`.* TO 'migrator'@'%';
FLUSH PRIVILEGES;
```

- `PROCESS`：`information_schema.processlist`，割接前确认没有活跃写入
- `RELOAD`：MySQL 8.0.21+ 的 `mysqldump --single-transaction` 会用到
- `REPLICATION CLIENT`：`SHOW MASTER STATUS`，记录 binlog 位点用于后续增量
- 都**只给到 `appdb.*`**，不要 `ON *.*`

`'%'` 在生产上一般不允许，能确定来源就写死网段：`'migrator'@'172.18.0.%'`。

---

## 三个必踩的坑，提前处理

### 坑 1：MySQL 8.0 的认证插件

MySQL 8.0 默认 `caching_sha2_password`，老版本 `libmysqlclient`（pgloader 依赖它）连不上，报
`Plugin caching_sha2_password could not be loaded`。

```sql
-- 迁移专用账号，临时改用 mysql_native_password
CREATE USER 'migrator'@'%' IDENTIFIED WITH mysql_native_password BY 'xxx';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, PROCESS, RELOAD,
      REPLICATION CLIENT ON `appdb`.* TO 'migrator'@'%';
FLUSH PRIVILEGES;
```

> MySQL 8.4 起 `mysql_native_password` 默认关闭，需要 `--mysql-native-password=ON` 启动才可用。
> 更干净的做法：升级 pgloader 到链接 MySQL 8.0 client 的版本，或用路径 B/C。

### 坑 2：序列没对齐 → 上线第一批写就冲突

pgloader 会建序列，但**不保证推进到 max(id)**。表现为上线后随机报
`duplicate key value violates unique constraint`。

`04_fix.sql` 第 2 节专门修这个，跑完必须确认"序列落后检查 = 0 行"。
**这条是迁移后第一大事故来源，不要省。**

### 坑 3：tinyint(1) 被判成布尔

pgloader 的默认规则里有这一条：

```
type tinyint to boolean when (= 1 precision) using tinyint-to-boolean
```

也就是说 **`tinyint(1)` 一律转成 PG 的 `boolean`**。而 MySQL 生态里 `tinyint(1)`
既用来存布尔（`is_admin`、`deleted`），也常被拿来存状态码（`status` 存 0/1/2/3）。
后者会在加载时报 `invalid input syntax for type boolean`，或者丢掉前导位。

`01_assess.sh` 会扫出所有 `tinyint(1)` 列并生成两个文件：

```bash
# 逐个列检查是否存在 0/1 之外的值（bad > 0 的列不能当布尔）
mysql --defaults-extra-file=work/.my.cnf -N -B <库名> \
  < work/out/check_tinyint1.sql | awk -F'\t' '$2+0>0'
```

`work/out/tinyint1_cast.txt` 是现成的 `column t.c to smallint` 片段，但**默认全部注释着**：

```text
-- tinyint(1) -> smallint 候选清单（全部注释，只放开校验 bad>0 的行）
--
--      column audit_logs.is_success to smallint,   -- 17011MB
--      column files.is_public to smallint,   -- 10437MB
--      column users.is_admin to smallint,   -- 10MB
```

**只把 `bad > 0` 的那几行去掉行首 `--`**，然后整份传进去即可，注释行会被跳过：

```bash
./03_load.sh --data-only --extra-cast work/out/tinyint1_cast.txt
```

全部注释时这个参数是**无操作**，所以先跑再挑也行。

> **不要把 27 行全放开。** `bool` 在 MySQL 里就是 `tinyint(1)`，改成 `smallint` 后
> 应用读出来是 `smallint` 而 Go 结构体等的是 `bool`，`Scan` 直接失败 —— 表现为
> 登录、列表页大面积报错。`bad = 0` 的列一律保持 `boolean`。
> 自定义规则**优先于**默认规则匹配，写在 CAST 段里才覆盖得掉 `boolean` 判定。

---

### 坑 4：排序规则 `_bin` / `_ci` 决定大小写行为，也决定翻页顺序

`01_assess.sh` 现在报的是**表级** `table_collation`，不是服务端默认值 —— 后者往往是
没人动过的 `utf8mb3_general_ci`，而表上由建表语句/ORM 显式指定了别的，看错一层结论就反了。

| 源库排序规则 | PG 侧等值比较 | 需要做什么 |
|---|---|---|
| `utf8mb4_bin` | 与 PG 一致（精确比较），`'A@B.com'` 查不到 `'a@b.com'` | 不用改。但要确认建库排序规则是码点序，否则 `ORDER BY` 结果不同 |
| `utf8mb4_general_ci` 等 `_ci`/`_ai_ci` | 变敏感，原本命中的查不到 | 对邮箱/用户名建 `lower()` 唯一索引，或装 `citext` 改列类型 |

两个容易被忽略的点：

- **`ORDER BY` 顺序会变。** `utf8mb4_bin` 是码点序（`Z` < `a`），PG 建成 `en_US.UTF-8`
  则按语言规则排（大小写混排）。如果应用用「按名称排序 + 游标翻页」，顺序变了会
  丢行或重复，且只在大数据量翻页时才暴露。建库用 `--locale=C.UTF-8` 可对齐。
- **尾随空格。** MySQL 的 `_bin` 是 PAD SPACE（`'a' = 'a '` 为真），PG 为假。
  若唯一索引依赖这一点去重，迁完会发现原本冲突的两行都存下来了。

---

## 常见问题

**Q: 跑脚本直接 `Segmentation fault`，一行日志都没有？**
bash 被栈溢出打死，不是环境问题。历史上出现过一次：`00_env.local.sh` 由 `00_env.sh` 拷贝而来，两份文件末尾都有"加载本地覆盖"的逻辑，于是 `00_env.local.sh` source 自己，无限递归到栈耗尽。
现已用哨兵变量 `_M2P_ENV_LOADED` 修掉。如果你的版本还报这个错，检查 `00_env.sh` 末尾是否有这段：

```bash
if [[ -z "${_M2P_ENV_LOADED:-}" ]]; then
  _M2P_ENV_LOADED=1
  ...
fi
```

诊断特征：`dmesg` 里是 `bash[pid]: segfault at <栈地址> ... error 6`，且故障地址贴着 `sp`。`error 6` 表示"向不存在的页面写"，等同栈溢出。

**Q: 跑完 `03_load.sh` 报 `duplicate key`，但源库没重复数据？**
目标表已有数据且没 drop。用 `./03_load.sh --fresh`。

**Q: 报 `invalid input syntax for type timestamp: "0000-00-00"`**
CAST 规则没生效，或用了路径 B 的 COPY。检查 `mysql2pg.runtime.load` 里 `zero-dates-to-null` 是否存在；路径 B 需先清洗数据。

**Q: 时间整体差了 8 小时？**
`DATETIME` 不该转 `timestamptz`。改 `mysql2pg.load`：`type datetime to timestamp`（不带 tz），并在 MySQL 会话固定 `time_zone='+00:00'`。

**Q: 中文变成乱码 `???`？**
`mysqldump` / `mysql` 都要加 `--default-character-set=utf8mb4`，PG 侧 `PGCLIENTENCODING=UTF8`（脚本已内置）。

**Q: 表名变成全小写了？**
pgloader 默认折叠标识符。MySQL 里如果有 `CamelCase` 表名，要么统一改成 snake_case（推荐），要么在 load 文件里加 `quote identifiers`（之后所有 SQL 都必须带双引号）。

**Q: 视图/存储过程呢？**
不会自动迁移。`01_assess.sh` 第 6 节会列出数量和清单，需要逐条重写。这是迁移里最花人力的部分，提前评估。

**Q: `05_verify.sh` 报 SUM_DIFF 但行数一致？**
多半是 `DECIMAL` 精度或 `FLOAT` 参与求和。浮点列不参与校验（脚本已排除），如果小数列报差异，检查目标列精度是否被降级。

---

## 不要做的事

- ❌ 跳过 `01_assess.sh` 直接加载 —— 无主键表、零日期、MyISAM 会在割接当天暴露
- ❌ 用"经验值"承诺停机窗口 —— 必须演练两次取实测值
- ❌ 只验证数据一致就宣布成功 —— 业务回归才是验收线
- ❌ 割接前不验证回滚路径 —— 回滚演练最容易被跳过，也最容易失败
- ❌ 迁移后忘记 `synchronous_commit=off` 改回 `on` —— 宕机会丢数据
- ❌ 在 MySQL 上直接 `TRUNCATE` 或下线 —— 至少保留 7 天只读实例

---

## 参考

- pgloader 文档：https://pgloader.readthedocs.io/
- PG 类型转换：https://www.postgresql.org/docs/current/datatype.html
- 行为差异详解：`docs/差异对照表.md`
- 时间轴与回滚：`docs/回滚与验收.md`
