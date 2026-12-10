// tests/nui/cityhall.spec.mjs — 市政厅 App（CH-B 档案优先）的场景。
//
// 断言五件事：
//   1. 卷宗封面 / 目录 01-03 / 身份卡字段全部来自服务端 snapshot，且 appQuery 只发
//      app_id/query、不带 citizenid；界面上没有申领/补办/支付等写操作按钮；
//   2. 执照表格行展示中文状态、状态说明、签发机关、到期日与文号后 6 位，
//      原始状态码不直出（B1/B2/B4）；
//   3. 签发记录按签发时间倒序，ref 只显示后 6 位，状态 chip 同样中文化；
//   4. 反向：quals/records 为空时必须出现带窗口号与材料的空状态；
//   5. 反向：identity_unavailable 时必须显示中文兜底错误条，不得出现错误码。
import {
  checkEqual,
  checkIncludes,
  checkTruthy,
  openCityHall,
  waitFor,
} from './harness.mjs';

const CITYHALL_APP = {
  id: 'cityhall',
  label: '市政厅',
  icon: '🏛️',
  queries: ['snapshot'],
  actions: [],
};

const PROFILE = {
  name: 'Test DXI',
  citizenid: 'DXI50064',
  birthdate: '1990-01-01',
  phone: '555-0100',
  job_label: 'Bus Driver',
  job_name: 'bus',
  org_id: 'bus_co',
  org_label: 'Bus Co',
  rank: 'Driver',
  class: 'civilian',
  public_office: false,
};

const EMPTY_TEXT = '尚无执照记录。请携带身份证明与公民编号前往市政厅一楼 3 号窗口申领。';

// 五张执照覆盖四种状态 + 未知状态回落。
const QUALS = [
  {
    qual_id: 'drive.light',
    label: '轻型车辆驾照',
    status: 'active',
    issuer: 'migration:v4.10',
    issued_at: '2026-12-08 21:20:16',
    expires_at: null,
    grandfathered: true,
    ref_tail: 'legacy',
  },
  {
    qual_id: 'drive.heavy',
    label: '重型车辆驾照',
    status: 'suspended',
    issuer: 'cityhall',
    issued_at: '2025-11-01 09:00:00',
    expires_at: '2027-06-30 00:00:00',
    grandfathered: false,
    ref_tail: 'heavy6',
  },
  {
    qual_id: 'hazmat',
    label: '危险品运输许可',
    status: 'pending',
    issuer: 'cityhall',
    issued_at: '2025-10-01 09:00:00',
    expires_at: null,
    grandfathered: false,
    ref_tail: 'hazmat',
  },
  {
    qual_id: 'weapon',
    label: '武器执照',
    status: 'expired',
    issuer: 'police',
    issued_at: '2025-01-02 08:00:00',
    expires_at: '2026-01-02 08:00:00',
    grandfathered: false,
    ref_tail: 'abcdef',
  },
  {
    qual_id: 'air.fixed',
    label: '固定翼飞行执照',
    status: 'revoked',
    issuer: 'cityhall',
    issued_at: '2024-05-06 10:00:00',
    expires_at: null,
    grandfathered: false,
    ref_tail: '123456',
  },
];

// 服务端 snapshot 的 records 已按 issued_at 倒序；测试数据保持同一口径，
// 用来钉住 UI 不重排、不丢行。
const RECORDS = [QUALS[0], QUALS[3], QUALS[4]];

const SNAPSHOT = {
  profile: PROFILE,
  quals: QUALS,
  records: RECORDS,
  generated_at: 1790000000,
  error: null,
};

function withCityHall(world, overrides = {}) {
  world.apps = [...world.apps, CITYHALL_APP];
  world.cityhall = { ...SNAPSHOT, ...overrides };
}

async function openTab(page, label) {
  await page.locator('.tabs button', { hasText: label }).click();
  // 同一页内的 tab 切换是同步的；给 Svelte 一个渲染帧。
  await page.waitForTimeout(30);
}

export const cityhallScenarios = [
  {
    surfaces: ['phone'],
    name: '市政厅 App：卷宗封面与身份卡字段来自服务端快照',
    async run({ page, world }) {
      withCityHall(world);
      await openCityHall(page, 'phone');

      const text = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('市政厅抬头', text, 'CITY OF LOS SANTOS');
      checkIncludes('市政厅副标题', text, 'DEPARTMENT OF RECORDS · 市政厅');
      checkIncludes('卷宗标题', text, '市民档案卷宗');
      checkIncludes('受限表达', text, '仅本人可查阅 · 需本人在场并出示身份证明。');
      checkIncludes('姓名来自快照', text, 'Test DXI');
      checkIncludes('CID 来自快照', text, 'DXI50064');
      checkIncludes('出生日期来自快照', text, '1990-01-01');
      checkIncludes('电话来自快照', text, '555-0100');
      checkIncludes('职业来自快照', text, 'Bus Driver');
      checkIncludes('组织来自快照', text, 'Bus Co');
      checkIncludes('身份类别本地化', text, '平民');
      checkIncludes('身份卡脚注带编号', text, '本卡由洛圣都民政局签发 · 编号 DXI50064');

      const tabs = page.locator('.tabs button');
      checkEqual('三个 tab', await tabs.count(), 3);
      const tabTexts = await tabs.allTextContents();
      for (const label of ['身份卡', '执照与许可', '签发记录']) {
        checkTruthy(`tab: ${label}`, tabTexts.some((item) => item.includes(label)));
      }
      for (const [no, label] of [
        ['01', '身份卡'],
        ['02', '执照与许可'],
        ['03', '签发记录'],
      ]) {
        // 编号必须与它自己的标签同键（旧写法 item.includes('01') 会让「编号渲染错位」也绿）。
        checkTruthy(
          `目录编号 ${no} 对应 ${label}`,
          tabTexts.some((item) => item.trim().startsWith(no) && item.includes(label)),
        );
      }

      // 只读身份查询：只带 app_id/query，不把 citizenid/name 传到服务端。
      const queryCall = world.calls.find(
        (call) => call.callback === 'appQuery' && call.payload?.query === 'snapshot',
      );
      checkEqual('查询 app_id', queryCall?.payload?.app_id, 'cityhall');
      checkEqual(
        '查询参数为空（只认 source）',
        Object.keys(queryCall?.payload?.params ?? {}).length,
        0,
      );

      // #629 的只读边界：界面上不得出现任何写操作按钮。
      for (const word of ['申领', '补办', '支付']) {
        checkEqual(
          `无「${word}」写操作按钮`,
          await page.locator('button').filter({ hasText: word }).count(),
          0,
        );
      }
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：执照表格行展示中文状态、说明、到期日与文号',
    async run({ page, world }) {
      withCityHall(world);
      await openCityHall(page, 'phone');
      await openTab(page, '执照与许可');

      checkEqual('执照行数', await page.locator('.qual-row').count(), 5);

      const text = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('qual_id 原样显示', text, 'drive.light');
      checkIncludes('中文执照名', text, '轻型车辆驾照');
      checkIncludes('签发机关', text, 'migration:v4.10');
      checkIncludes('继承资质标记', text, '继承资质');
      checkIncludes('无到期日显示长期有效', text, '长期有效');
      checkIncludes('到期日带「至」', text, '至 2027-06-30 00:00:00');
      checkIncludes('已过期说明带原到期日', text, '原到期日 2026-01-02 08:00:00，须前往市政厅续期。');
      checkIncludes('文号后 6 位说明', text, '文号仅显示后 6 位');
      checkIncludes('文号后 6 位渲染', text, '···legacy');

      const active = page.locator('.status-chip.active');
      checkEqual('active chip 数量', await active.count(), 1);
      checkEqual('active chip 文案', (await active.textContent())?.trim(), '有效');

      const suspended = page.locator('.status-chip.suspended');
      checkEqual('suspended chip 数量', await suspended.count(), 1);
      checkEqual('suspended chip 文案', (await suspended.textContent())?.trim(), '暂停使用');

      const expired = page.locator('.status-chip.expired');
      checkEqual('expired chip 数量', await expired.count(), 1);
      checkEqual('expired chip 文案', (await expired.textContent())?.trim(), '已过期');

      const revoked = page.locator('.status-chip.revoked');
      checkEqual('revoked chip 数量', await revoked.count(), 1);
      checkEqual('revoked chip 文案', (await revoked.textContent())?.trim(), '已吊销');

      const unknown = page.locator('.status-chip.unknown');
      checkEqual('未知状态 chip 数量', await unknown.count(), 1);
      checkEqual('未知状态 chip 文案', (await unknown.textContent())?.trim(), '状态待核');

      checkIncludes('有效状态说明', text, '可用于日常驾驶与常规核验。');
      checkIncludes('暂停状态说明', text, '由签发机关作出，请联系作出机关复核。');
      checkIncludes('吊销状态说明', text, '不可恢复，如需重新取得须全套重新申领。');
      checkTruthy(
        '原始状态码不直出',
        !/(active|suspended|revoked|expired|pending)/.test(text),
      );
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：签发记录倒序，ref 只显示后 6 位',
    async run({ page, world }) {
      withCityHall(world);
      await openCityHall(page, 'phone');
      await openTab(page, '签发记录');

      const rows = page.locator('.record-row');
      checkEqual('记录条数', await rows.count(), 3);

      const first = (await rows.nth(0).textContent()) ?? '';
      const second = (await rows.nth(1).textContent()) ?? '';
      const third = (await rows.nth(2).textContent()) ?? '';

      checkIncludes('新发标记', first, '+ 新发');
      checkIncludes('最新一条是 drive.light', first, '轻型车辆驾照');
      checkIncludes('最新一条签发时间', first, '2026-12-08');
      checkIncludes('第二条是 weapon', second, '2025-01-02');
      checkIncludes('最后一条是 air.fixed', third, '2024-05-06');
      checkTruthy('记录按时间倒序', first.includes('2026-12-08') && third.includes('2024-05-06'));

      checkEqual('记录状态中文（有效）', (await rows.nth(0).locator('.status-chip').textContent())?.trim(), '有效');
      checkEqual('记录状态中文（已过期）', (await rows.nth(1).locator('.status-chip').textContent())?.trim(), '已过期');
      checkEqual('记录状态中文（已吊销）', (await rows.nth(2).locator('.status-chip').textContent())?.trim(), '已吊销');

      const text = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('ref 只显示后 6 位', text, '···legacy');
      checkIncludes('文号后 6 位说明', text, '文号仅显示后 6 位');
      checkTruthy('完整 ref 不出现在页面', !text.includes('qual:drive.light'));
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：反向断言 —— 空快照必须出现带窗口号的空状态',
    async run({ page, world }) {
      withCityHall(world, { quals: [], records: [] });
      await openCityHall(page, 'phone');

      await openTab(page, '执照与许可');
      const emptyQuals = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('执照空状态', emptyQuals, EMPTY_TEXT);
      checkEqual('空快照不渲染执照行', await page.locator('.qual-row').count(), 0);
      checkTruthy('空快照不出现 qual_id', !emptyQuals.includes('drive.light'));

      await openTab(page, '签发记录');
      const emptyRecords = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('记录空状态', emptyRecords, EMPTY_TEXT);
      checkEqual('空快照不渲染记录行', await page.locator('.record-row').count(), 0);
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：identity_unavailable 显示中文兜底且不出错误码',
    async run({ page, world }) {
      world.apps = [...world.apps, CITYHALL_APP];
      world.cityhall = {
        profile: PROFILE,
        quals: [],
        records: [],
        generated_at: 0,
        error: 'identity_unavailable',
      };
      await openCityHall(page, 'phone');

      const errorText = await waitFor(
        async () => {
          const value = (await page.locator('.error-bar').textContent().catch(() => '')) ?? '';
          return value.includes('档案暂时无法调取') ? value : false;
        },
        5000,
        '身份服务不可用时必须显示中文兜底错误条',
      );
      checkIncludes('错误条中文兜底', errorText, '档案暂时无法调取 · 民政系统未响应');
      checkIncludes('错误条给下一步', errorText, '请稍后在市政厅终端重试');
      checkTruthy('错误条不出「加载失败：」', !errorText.includes('加载失败：'));

      const pageText = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkTruthy('错误码不直出', !pageText.includes('identity_unavailable'));

      await openTab(page, '执照与许可');
      const emptyText = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('错误态仍显示空状态', emptyText, EMPTY_TEXT);
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：查询失败只出错误条，不给窗口号（不把宕机说成未登记）',
    async run({ page, world }) {
      world.apps = [...world.apps, CITYHALL_APP];
      // success=false：snapshot 恒为 null，此时「请前往 1 号窗口」是错误引导（冷审 #644 P1）。
      world.cityhallFail = { error: 'no_response' };
      await openCityHall(page, 'phone');

      const text = await waitFor(
        async () => {
          const value = (await page.locator('.cityhall-app').textContent().catch(() => '')) ?? '';
          return value.includes('档案暂时无法调取') ? value : false;
        },
        5000,
        '查询失败必须显示错误条',
      );

      checkIncludes('错误条照常给下一步', text, '请稍后在市政厅终端重试');
      checkTruthy('失败态不给窗口号', !text.includes('1 号窗口'));
      checkTruthy('失败态不说「暂未查到本人身份登记」', !text.includes('暂未查到本人身份登记'));
      checkTruthy('失败态不直出错误码', !text.includes('no_response'));
    },
  },
];
