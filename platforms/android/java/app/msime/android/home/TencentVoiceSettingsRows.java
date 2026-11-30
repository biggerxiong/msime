package app.msime.android.home;

import android.content.Context;
import android.text.InputType;
import android.widget.EditText;
import app.msime.android.TextPolicy;
import app.msime.android.TencentAsrCodec;
import org.json.JSONObject;

/**
 * 腾讯云混元识别的三项凭据行：AppID、SecretID 与 SecretKey。
 *
 * <p>三项都只经已有的私密输入和 HostTask 保存到本机共享偏好，沿用换服务时的凭据分槽规则：
 * AppID 和 SecretID 是腾讯云自己的字段，SecretKey 与其他识别服务一样写 `asr_token` 和
 * `asr_tokens["tencent"]`。这里不提供自定义地址；签名地址由共享 Rust 在每次开始识别时现签。
 */
final class TencentVoiceSettingsRows {
    /** 字段名和校验都放在协议层，避免设置页和运行时各有一份。 */
    static final String APP_ID = TencentAsrCodec.APP_ID;
    static final String SECRET_ID = TencentAsrCodec.SECRET_ID;

    /** 保存一个字段；由 VoicePage 接到现有 HostTask 写偏好的流程上。 */
    interface Saver {
        void save(String member, String value);
    }

    private TencentVoiceSettingsRows() {}

    /**
     * 把三行加到识别服务卡片里。SecretKey 的对话框和分槽由 VoicePage 现有的 `editToken`
     * 处理，这里只接它的入口，避免第二套凭据写入逻辑。
     */
    static void render(Context context, GroupCard service, JSONObject voice, boolean hasSecretKey,
                       Saver saver, Runnable editSecretKey) {
        String appId = text(voice, APP_ID);
        service.nav("App ID", null, setLabel(appId), () -> editAppId(context, appId, saver));
        String secretId = text(voice, SECRET_ID);
        service.nav("SecretID", null, setLabel(secretId), () -> editSecretId(context, saver));
        service.nav("SecretKey", null, hasSecretKey ? "已设置" : "未设置", editSecretKey);
    }

    static boolean validAppId(String value) {
        return TencentAsrCodec.validAppId(value);
    }

    /** SecretID 的格式和共享凭据预检都在协议层，超出的值在保存前就挡住。 */
    static boolean validSecretId(String value) {
        return TencentAsrCodec.validSecretId(value);
    }

    private static void editAppId(Context context, String current, Saver saver) {
        InputDialog dialog = new InputDialog(context, "App ID", "腾讯云控制台的 AppID，只保存在本机");
        EditText field = dialog.addField("App ID", current, InputType.TYPE_CLASS_NUMBER);
        dialog.setValidator(values -> {
            boolean valid = validAppId(values.get(0));
            field.setError(valid ? null : "App ID 只能是数字");
            return valid;
        });
        dialog.setPrimary("保存", values -> saver.save(APP_ID,
            TextPolicy.trimUnicodeWhitespace(values.get(0))));
        dialog.show();
    }

    private static void editSecretId(Context context, Saver saver) {
        InputDialog dialog = new InputDialog(context, "SecretID",
            "腾讯云访问密钥的 SecretID，只保存在本机；留空表示删除");
        // 不回显旧值：已经保存过的 SecretID 只显示「已设置」。
        EditText field = dialog.addField("SecretID", "",
            InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        dialog.setValidator(values -> {
            boolean valid = validSecretId(values.get(0));
            field.setError(valid ? null : "SecretID 只能包含字母、数字、下划线和短横线");
            return valid;
        });
        dialog.setPrimary("保存", values -> saver.save(SECRET_ID,
            TextPolicy.trimUnicodeWhitespace(values.get(0))));
        dialog.show();
    }

    private static String text(JSONObject voice, String key) {
        Object raw = voice.opt(key);
        return TextPolicy.trimUnicodeWhitespace(raw instanceof String value ? value : "");
    }

    private static String setLabel(String value) {
        return value.isEmpty() ? "未设置" : "已设置";
    }
}
