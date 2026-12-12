# LiveUnarchiver

iOS 自用解压 APP，只在 LiveContainer 里侧载自用，不占签名位置。

要求：
- 直接选择本机文件位置，解压后文件只放在用户指定的本机目录，不单独存放在 APP 容器里
- 主要格式 zip / rar / 7z，文件通常 1-10GB，有带密码和分卷的

当前阶段：最小原型。只验证 LiveContainer 里文件选择器 / 选文件夹 / 写指定目录是否可用，还不解压。

编译：GitHub Actions macOS runner，`CODE_SIGNING_ALLOWED=NO`，产出未签名 IPA，导入 LiveContainer。
