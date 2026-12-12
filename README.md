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
