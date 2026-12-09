// tests/nui/identity.spec.mjs — S8b (#546) 身份投影在手机 UI 上的只读展示。
//
// 契约：服务端 getPhoneData 的 career 里带 core-identity 的
// metadata.identity 投影（class / office / orgs / quals）；UI 只渲染，
// 不在前端做授权。这里的 world.player.career 就是该投影的确定性快照。
//
// 反向注入验证点（实现里可删对应分支复现）：
//   * 删掉 JobBoard 的 office 判断 → 「office mayor 可发布」红；
//   * 删掉 JobBoard 的 legacy 回退 → 「无 office mayor 可发布」红；
//   * 删掉 MDT 的 office 字段渲染 → officer office 用例红。

import {
  checkEqual,
  checkIncludes,
  checkTruthy,
  openJobBoard,
  openMdt,
  waitFor,
} from './harness.mjs';

const OFFICE_MAYOR = {
  job_name: 'mayor',
  job_label: 'Mayor',
  primary_role: 'mayor',
  rank_tier: 'mid',
  class: 'public_office',
  office: {
    office_id: 7,
    branch: 'administration',
    agency: 'city',
    rank: 2,
    rank_name: 'Supervisor',
    jurisdiction: 'city',
    status: 'active',
  },
  orgs: [{ org_id: 'cityhall', post: 'mayor', rank: 'Supervisor', is_primary: true }],
  quals: { 'drive.light': { status: 'active', kind: 'license' } },
  certs: [],
};

const LEGACY_MAYOR = {
  job_name: 'mayor',
  job_label: 'Mayor',
  primary_role: 'mayor',
  rank_tier: 'leader',
  certs: [],
};

export const identityScenarios = [
  {
    name: 'JobBoard：office 投影优先，显示 class/agency/rank 并给出发布入口',
    async run({ page, world, surface }) {
      world.player.career = { ...OFFICE_MAYOR };
      await openJobBoard(page, surface);

      const card = page.locator('.jobboard-app .career-profile-card');
      const job = card.locator('.profile-job');
      await waitFor(
        async () => (await job.getAttribute('data-office-agency')) === 'city',
        8000,
        '身份卡应收到 office 投影',
      );

      checkEqual('office agency 应落到 data 属性', await job.getAttribute('data-office-agency'), 'city');
      checkEqual('office rank_name 应落到 data 属性', await job.getAttribute('data-office-rank'), 'Supervisor');
      checkIncludes('office 应优先于 legacy job_label', await job.textContent(), 'city · Supervisor');
      checkEqual('class 投影应为 public_office', await job.getAttribute('data-identity-class'), 'public_office');
      checkEqual(
        'class 徽标应标记 public_office',
        await card.locator('.profile-class').getAttribute('data-class'),
        'public_office',
      );
      checkIncludes('身份卡应显示资质摘要', await card.textContent(), '资质 1/1 生效');

      const entry = page.locator('.jobboard-app .publish-entry');
      await entry.waitFor({ state: 'visible', timeout: 5000 });
      checkIncludes('发布入口应说明用途', await entry.textContent(), '城市工程发布');

      // 发布入口打开现有的市长页（不新开 App，也不在前端做授权）。
      await entry.locator('button').click();
      await page.locator('.mayor-app').waitFor({ state: 'visible', timeout: 5000 });
    },
  },
  {
    name: 'JobBoard：无 office 的 legacy mayor 仍显示旧职业并可发布',
    async run({ page, world, surface }) {
      world.player.career = { ...LEGACY_MAYOR };
      await openJobBoard(page, surface);

      const card = page.locator('.jobboard-app .career-profile-card');
      const job = card.locator('.profile-job');
      await waitFor(
        async () => ((await job.textContent()) ?? '').trim() === 'Mayor',
        8000,
        'legacy mayor 应显示 job_label 回退',
      );

      checkEqual('无 office 时 data-office-agency 为空', await job.getAttribute('data-office-agency'), '');
      checkEqual('legacy 角色 class 缺省 civilian', await job.getAttribute('data-identity-class'), 'civilian');
      checkEqual(
        'legacy 角色应显示市民徽标',
        await card.locator('.profile-class').getAttribute('data-class'),
        'civilian',
      );
      await page.locator('.jobboard-app .publish-entry').waitFor({ state: 'visible', timeout: 5000 });
      checkTruthy(
        'legacy mayor 的发布入口应可点击',
        await page.locator('.jobboard-app .publish-entry button').isEnabled(),
      );
    },
  },
  {
    name: 'JobBoard：office 停职时保留 office 展示但隐藏发布入口',
    async run({ page, world, surface }) {
      world.player.career = {
        ...OFFICE_MAYOR,
        office: { ...OFFICE_MAYOR.office, status: 'suspended' },
      };
      await openJobBoard(page, surface);

      const card = page.locator('.jobboard-app .career-profile-card');
      const job = card.locator('.profile-job');
      await waitFor(
        async () => (await card.locator('.office-status').count()) > 0,
        8000,
        '停职 office 应渲染状态',
      );

      checkIncludes('停职后 office 仍显示 agency/rank', await job.textContent(), 'city · Supervisor');
      checkEqual(
        '停职状态应可见',
        (await card.locator('.office-status').textContent())?.trim(),
        'suspended',
      );
      // office 存在但非 active：服务端不回退 legacy，前端也不该给入口。
      checkEqual('停职 office 不显示发布入口', await page.locator('.jobboard-app .publish-entry').count(), 0);
    },
  },
  {
    name: 'MDT：officer 行显示 office.agency · rank_name，无 office 回退旧 grade',
    async run({ page, world, surface }) {
      world.units = [
        { citizenid: 'COP001', name: 'Alice Adams', callsign: '1-ADAM-12', dept: 'LSPD', status: 'available', incident_id: null },
        { citizenid: 'COP002', name: 'Bob Brown', callsign: '2-LINCOLN-7', dept: 'LSPD', status: 'busy', incident_id: 6 },
      ];
      world.officers = [
        {
          citizenid: 'COP001',
          name: 'Alice Adams',
          grade: 2,
          office: {
            office_id: 7,
            branch: 'security',
            agency: 'lspd',
            rank_name: 'Sergeant',
          },
        },
        { citizenid: 'COP002', name: 'Bob Brown', grade: 1, office: null },
      ];
      await openMdt(page, surface);

      const rows = page.locator('.mdt [data-pane="units"] section.card .row');
      await waitFor(
        async () => (await rows.filter({ hasText: 'Alice Adams' }).count()) > 0,
        8000,
        '在勤单位应渲染 Alice',
      );

      const alice = rows.filter({ hasText: 'Alice Adams' }).first();
      await waitFor(
        async () => ((await alice.textContent()) ?? '').includes('lspd · Sergeant'),
        8000,
        'officer 行应显示 office 快照',
      );
      checkIncludes('office 应显示 agency · rank_name', await alice.textContent(), 'lspd · Sergeant');

      const bob = rows.filter({ hasText: 'Bob Brown' }).first();
      checkIncludes('无 office 应回退旧 grade', await bob.textContent(), '职级 1');
      checkEqual(
        'officers 查询应带上 app_id',
        world.calls.find((call) => call.callback === 'appQuery' && call.payload?.query === 'officers')?.payload?.app_id,
        'police_mdt',
      );
    },
  },
];
