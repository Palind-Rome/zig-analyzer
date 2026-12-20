# zig-analyzer for Winc

The [Winc](https://github.com/DEEIX-AI/Winc) plugin for the
[zig-analyzer](https://github.com/jinzhongjia/zig-analyzer) Zig language server. It is in
[`plugins/zig-analyzer`](plugins/zig-analyzer/README.md), in the layout of the
[Winc plugin registry](https://github.com/DEEIX-AI/winc-registry/blob/main/docs/plugins/README.md).

The repository `jinzhongjia/zig-analyzer.winc` is a read-only mirror of
[`editors/winc`](https://github.com/jinzhongjia/zig-analyzer/tree/main/editors/winc) in the
zig-analyzer repository, where the plugin is developed: report issues and send pull requests there.

To install it from Winc's plugin marketplace, choose **Settings > Plugins > Browse** and search for
`zig-analyzer`. Or choose **Settings > Plugins > Add Plugin > Install from Git URL** and enter
`https://github.com/jinzhongjia/zig-analyzer.winc`.

To try a local checkout, choose **Settings > Plugins > Add Plugin > Load Development Plugin** and
select `plugins/zig-analyzer`. `winc plugin check plugins/zig-analyzer` checks the manifest.
