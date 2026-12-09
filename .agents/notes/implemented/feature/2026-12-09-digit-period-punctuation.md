# Agent Note: 数字后的句号可以单独用英文

Status: implemented

## Problem

「数字后直出」（`smart_punctuation_direct_digit`）把数字后面的逗号、句号、冒号绑在一起，而且默认开。想留下 `1.` 的英文句号、又让 `1,` 和 `12:30` 回到中文标点的人，只能把整项关掉，句号也一起变回「。」。

## Decision

偏好 `smart_punctuation_digit_period`（设置页「数字后的句号用英文」）默认关，缺键按关读，关着时不写进文档。它只在智能标点开着、中文标点、没有组字、标点锁跟随、光标前一个字符是 ASCII 数字 `0`–`9`、这次按的是句号时，把句号留给宿主按 ASCII 上屏。逗号、冒号、字母后的标点不看它。

`smart_punctuation_direct_digit` 开着时，数字后的句号本来就是 ASCII，这个开关不改变那条结果。两个都关时，数字后的句号仍是「。」。智能标点总开关来回切时仍只连着写数字后直出和字母后直出，不写这个键；账号同步里它是单独的 `input.smart_punctuation_digit_period`，总开关变化不改它。一次性迁移 `settle_smart_punctuation_default` 也不碰它。总开关开着、两半都关时，设置页那句「暂不生效」只在这个开关也关着时出现；它开着时数字后的句号仍会变成英文，这句提示就不显示。

判定在 `punctuation::route`。走 `msime_client_punctuation_with_context` 的宿主（macOS、iOS、Android、HarmonyOS、Fcitx5）读已应用的偏好。Windows TSF 和 Linux IBus 各自有一份同样的判断：Windows 用追加在配置帧末尾的 `SmartPunctuationDigitPeriodChanged`（39，载荷 `0`/`1`），旧 TIP 丢掉这个帧；IBus 在 `smart_punctuation_keeps_ascii_after` 里看当前标点键。两处在 Server 或偏好还没到时都按关。

界面放在已经有「数字后直出」的那一行下面：共享标点页（macOS、Linux、HarmonyOS 的设置仍在这里）、Windows 现代设置和 Win7、iOS。说明在标题旁的「?」。Android 设置页没有「数字后直出」这一行，键盘仍按这份偏好走，开关本身要等别的设备同步过来，或者以后在 Android 上补一行。

Windows 安装模板 `config.default.toml` 不增加这一项。模板里智能标点仍是原来的五项，出厂手感不变。

## Alternatives considered

把「数字后直出」收成只处理句号，逗号和冒号恢复中文。最强的理由是少一个开关，用户不用理解两个都管句号的项。没有采用：[智能标点默认开启](../feature/2026-10-16-smart-punctuation-default-on.md) 把数字后直出默认打开，就是为了 `0.10.1` 和 `12:30` 一起留成英文。收窄它会改掉所有人现在的逗号和冒号，这次没有那份授权。

不加开关，只让用户关掉「数字后直出」。最强的理由是现成的开关已经能管句号。没有采用：关掉之后逗号、冒号和句号一起变回中文，做不到只留句号。

## Consequences

收益是可以单独保留数字后的英文句号，逗号和冒号仍由「数字后直出」决定。两秒内再按一次句号换回「。」的手势不变。全角输入开着时，这个英文句号仍会写成全角「．」，和数字后直出同一条路。

代价是句号有两个开关能打开它，设置页上要看清「数字后直出」已经包含句号。macOS、Linux、HarmonyOS 的这一行加在仍在使用的共享设置页上，和[全部界面改为原生](../../proposed/architecture/2026-11-03-all-native-ui.md)里「`packages/ui` 不加新设置」冲突；这三个平台的设置页还没迁走，不加这一行就没有地方打开它。Android 本机设置暂时没有这一行。
