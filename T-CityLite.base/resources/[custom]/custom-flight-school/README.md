# custom-flight-school（S9b / #653）

LSIA 航校：首次飞行员资质考试的玩法资源。服务端创建考试会话、绑定教练机、每秒采样；
客户端只画检查点、Sandy 降落圈和 HUD。

## 入口

- `/flighttest`：在 LSIA 航校（坐标见 config.lua）报名并开始考试，收费 $1000 cash。
- `/flighttest cancel`：中止当前考试。

## 规则来源

- 检查点、降落点、半径、时间窗全部读 core-identity 的 Config.Exam；
  fxmanifest 用 @core-identity/config/exam.lua 加载，本资源不复制第二份规则。
- 通过/失败只由服务端采样 + core-identity 的 IdentityExam 判定；客户端没有
  上报坐标或“passed”的入口。
- 通过后调用 custom-certificates 的 GrantLicense，发照证据形状由 core-identity
  的 ValidateEvidence 校验。

## 开关

`pilot_exam_required` 默认 0：市政厅直接购买、现有驾驶行为都不变。
S9b 不打开它；何时切到 1 由运维在真机验证后决定。

另有 `flight_school_enabled`（默认 1）：设成 0/false 可临时关闭报名，不需要停资源。

## 旧 quest

本资源不使用 custom-quest 的 pilot_license_exam quest。S9b 不删除、不改它的 reward；
按 docs/plan/identity-authority/03-pilot-license-exam.md 的分片，S9c 再退役旧 quest
并补手机文案。
