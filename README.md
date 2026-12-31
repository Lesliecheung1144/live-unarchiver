# LiveUnarchiver

iOS 自用解压 APP，只在 LiveContainer 里侧载自用，不占签名位置。

要求：
- 直接选择本机文件位置，解压后文件只放在用户指定的本机目录，不单独存放在 APP 容器里
- 主要格式 zip / rar / 7z，文件通常 1-10GB，有带密码和分卷的
- LiveContainer 里必须开启该 app 的「修复文件导入 / Fix File Picker」，否则选不了文件夹（真机已验证）

v0.2：选输入文件夹列压缩包，点选一个，选输出目录，解压到输出目录下同名子文件夹。
密码输入、进度、取消、剩余空间提示、防路径穿越、重名不覆盖。

引擎：
- ZIP: SSZipArchive (ZipArchive, minizip-ng) — AES/传统密码、zip64、流式写盘；分卷 ZIP 支持有限；ZIP 取消无法中途中断（解完当前包后提示已取消）
- RAR: UnrarKit (UnRAR) — RAR4/RAR5、密码、分卷
- 7z: PLzmaSDK — 加密/加密文件名、分卷、文件流、>4GB

编译：GitHub Actions macOS runner，`CODE_SIGNING_ALLOWED=NO`，产出未签名 IPA，导入 LiveContainer。

v0.4：新增「压缩」页签。多选文件/文件夹，选输出目录，包名/格式/等级/密码/分卷/排除垃圾文件，进度与取消，压缩后校验（ZIP/7z 列目录 + SHA-256），历史记录区分压缩/解压。
- ZIP: SSZipArchive 实例 API，AES 密码、等级 0/6/9、UTF-8 文件名标记；分卷为成品切分 .zip.001…
- 7z: PLzmaSDK Encoder，LZMA2、密码+加密文件名、原生分卷 .7z.001…
- TAR / TAR.GZ / TAR.BZ2 / TAR.ZST: 自写流式 ustar/pax + zlib/bzip2/zstd，大文件不进内存；TAR.XZ 经输出目录临时 tar + PLzmaSDK xz
- TAR 系列不支持密码（格式本身限制）；RAR 创建不支持（专有格式，无合法开源编码库），解压 RAR 不受影响

v0.4.1：解压补齐 TAR 系列（TAR / TAR.GZ / TAR.BZ2 / TAR.XZ / TAR.ZST，含 .tgz/.tbz2/.txz/.tzst 别名），自己压的 TAR 包自己能解。
- 流式 ustar/pax/GNU 长名解析，中文文件名 UTF-8（GBK 兜底）；gzip/bzip2/zstd 流式解压，xz 经输出目录临时 tar + PLzmaSDK
- 分卷 .tar.gz.001… 选第一卷自动拼接；防路径穿越、符号链接逃逸拦截、硬链接仅限包内、重名不覆盖、进度/取消/历史与其它格式一致
- TAR 系列不支持密码（格式限制）

v0.5：新增「删除」页签，永久删除带进度。
- 选要删的东西所在的文件夹（或一键借用输入文件夹/输出目录），列表勾选文件/文件夹，可多选，含隐藏文件
- 先递归统计文件数、文件夹数与总大小，确认页写清永久删除后才动手；逐个文件删除，进度条显示已删个数与已释放大小
- 直接从本机移除，不进「最近删除」，不用再删第二遍；可取消（已删的删了、剩下的留着，如实汇报）
- 安全：只能删所选文件夹的直接子项，所选文件夹本身不会被删；符号链接只删链接、不追目标；文件夹只删空目录（rmdir），统计之后新增进文件夹的文件不会被顺带删除、文件夹会保留并汇报；删不掉的继续删其他的，最后汇总；删除记入历史

v0.5.1：删除页签可点进子文件夹（右侧「进入」/返回上一级），权限仍走所选文件夹。
- 用途：选「我的 iPhone」最外层（File Provider Storage）后列表会显示隐藏的 .Trash，可进入废纸篓目录只删卡住的项目；.Trash 本身禁止勾选删除
