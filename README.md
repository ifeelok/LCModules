# LCModules

LiveContainer 模块管理插件，替代原生模块页：签名状态一目了然，只签未签名的，不用全签整个目录。

## 功能

- 独立「模块」页签（在 LiveContainer 的 UIAddOn 设置里禁用原生模块页）
- 分组列表：UIAddOns / global / 应用专属文件夹，按修改时间新到旧
- 签名状态：已签名 / 未签名标红，单个签名或一键签全部未签名的（调用 LC 内部签名，用 LC 里导入的证书）
- 启用/禁用开关、导入、删除、重命名、移动到其他文件夹、分享导出
- 新建文件夹、多选批量签名/删除、搜索
- 插件自更新

## 安装

下载 Release 里的 `LCModules.dylib`，放到 `Documents/Tweaks/UIAddOns/`，在 LiveContainer 里签名并启用，彻底退出重开。然后在 UIAddOn 设置里禁用原生模块页。

## 说明

签名调用 LiveContainer 私有接口 `+[LCUtils signFilesWithURLs:completionHandler:]`，LC 大改版可能需要跟进适配。签名后需重启 LiveContainer 生效。
