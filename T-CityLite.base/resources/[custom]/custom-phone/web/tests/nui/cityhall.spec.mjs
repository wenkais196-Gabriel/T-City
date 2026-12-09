// tests/nui/cityhall.spec.mjs — 市政厅 App（只读身份卡 / 执照 / 签发记录）的场景。
//
// 断言四件事：
//   1. 身份卡字段全部来自服务端 snapshot，且 appQuery 只发 app_id/query、不带 citizenid；
//   2. 执照页展示中文名 + qual_id + 四种状态 chip（active/expired/revoked）；
//   3. 签发记录按签发时间倒序，ref 只显示后 6 位；
//   4. 反向：quals/records 为空时必须出现空状态；身份服务不可用时必须显示错误条。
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
    qual_id: 'boat',
    label: '船舶驾驶执照',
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
const RECORDS = [QUALS[0], QUALS[1], QUALS[2]];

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
    name: '市政厅 App：身份卡字段来自服务端快照',
    async run({ page, world }) {
      withCityHall(world);
      await openCityHall(page, 'phone');

      const text = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('市政厅抬头', text, 'CITY OF LOS SANTOS');
      checkIncludes('市政厅副标题', text, 'DEPARTMENT OF RECORDS · 市政厅');
      checkIncludes('姓名来自快照', text, 'Test DXI');
      checkIncludes('CID 来自快照', text, 'DXI50064');
      checkIncludes('出生日期来自快照', text, '1990-01-01');
      checkIncludes('电话来自快照', text, '555-0100');
      checkIncludes('职业来自快照', text, 'Bus Driver');
      checkIncludes('组织来自快照', text, 'Bus Co');
      checkIncludes('身份类别本地化', text, '平民');
      checkIncludes('签发声明', text, '本卡由洛圣都民政局签发');

      const tabs = page.locator('.tabs button');
      checkEqual('三个 tab', await tabs.count(), 3);
      for (const label of ['身份卡', '执照与许可', '签发记录']) {
        checkTruthy(`tab: ${label}`, (await tabs.allTextContents()).some((item) => item.includes(label)));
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
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：执照页展示中文名、qual_id 与状态 chip',
    async run({ page, world }) {
      withCityHall(world);
      await openCityHall(page, 'phone');
      await openTab(page, '执照与许可');

      const text = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('qual_id 原样显示', text, 'drive.light');
      checkIncludes('中文执照名', text, '轻型车辆驾照');
      checkIncludes('签发机关', text, 'migration:v4.10');
      checkIncludes('继承资质标记', text, '继承资质');
      checkIncludes('无到期日显示长期有效', text, '长期有效');

      const active = page.locator('.status-chip.active');
      checkEqual('active chip 数量', await active.count(), 1);
      checkEqual('active chip 文案', (await active.textContent())?.trim(), 'active');

      const expired = page.locator('.status-chip.expired');
      checkEqual('expired chip 数量', await expired.count(), 1);
      checkEqual('expired chip 文案', (await expired.textContent())?.trim(), 'expired');

      const revoked = page.locator('.status-chip.revoked');
      checkEqual('revoked chip 数量', await revoked.count(), 1);
      checkEqual('revoked chip 文案', (await revoked.textContent())?.trim(), 'revoked');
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
      checkIncludes('最后一条是 boat', third, '2024-05-06');
      checkTruthy('记录按时间倒序', first.includes('2026-12-08') && third.includes('2024-05-06'));

      const text = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('ref 只显示后 6 位', text, '···legacy');
      checkTruthy('完整 ref 不出现在页面', !text.includes('qual:drive.light'));
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：反向断言 —— 空快照必须出现空状态',
    async run({ page, world }) {
      withCityHall(world, { quals: [], records: [] });
      await openCityHall(page, 'phone');

      await openTab(page, '执照与许可');
      const emptyQuals = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('执照空状态', emptyQuals, '尚无执照记录，请前往市政厅申领');
      checkEqual('空快照不渲染执照行', await page.locator('.qual-card').count(), 0);
      checkTruthy('空快照不出现 qual_id', !emptyQuals.includes('drive.light'));

      await openTab(page, '签发记录');
      const emptyRecords = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('记录空状态', emptyRecords, '尚无执照记录，请前往市政厅申领');
      checkEqual('空快照不渲染记录行', await page.locator('.record-row').count(), 0);
    },
  },
  {
    surfaces: ['phone'],
    name: '市政厅 App：identity_unavailable 显示错误条与空状态',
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
          return value.includes('身份服务不可用') ? value : false;
        },
        5000,
        '身份服务不可用时必须显示错误条',
      );
      checkIncludes('错误条带本地化文案', errorText, '身份服务不可用');

      await openTab(page, '执照与许可');
      const text = (await page.locator('.cityhall-app').textContent()) ?? '';
      checkIncludes('错误态仍显示空状态', text, '尚无执照记录，请前往市政厅申领');
    },
  },
];
