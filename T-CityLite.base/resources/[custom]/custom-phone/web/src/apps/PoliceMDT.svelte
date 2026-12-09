<script lang="ts">
  import { formatClock, formatAgo } from '../utils/time';
  import { onMount } from 'svelte';
  import { registerNuiEvent, reportAppState } from '../utils/nui';
  import { get } from 'svelte/store';
  import { pendingNavTab } from '../stores/phone';
  import { playerData } from '../stores/phone';
  import { requestAppQuery as queryApp, requestAppAction as appAction } from '../core/request';
  import AppSurface from '../components/AppSurface.svelte';
  import Pane from '../components/Pane.svelte';
  import { PANE_CONTRACT as DISPATCH_PANES } from './contracts/police_mdt.panes';

  type Unit = { citizenid: string; name: string; callsign: string; dept: string; status: string; incident_id: number | null };
  type AllowedAction = { allowed: boolean; reason?: string | null; label?: string | null };
  type Incident = {
    id: number; code: string; title: string; description: string; priority: number; status: string;
    disposition?: string | null; npc_template?: string | null; created_at: string;
    x?: number; y?: number; z?: number;
    // 服务端下发的判定结果（IncidentActionState 的投影）：前端只渲染，不自己算规则
    units?: { citizenid: string; role?: string }[];
    primary?: string | null;
    actions?: { claim?: AllowedAction; clear?: AllowedAction };
  };
  type Charge = { id: number | string; label: string; minutes: number; fine: number };
  // P6-4 草稿箱：agent 解析出的 call 卡（status='draft'），未上板。
  // review = 服务端判定 agent 没把握（码位被降级 / 描述过短），前端只负责分道。
  type Draft = {
    id: number; code: string; title: string; description: string;
    priority: number; review: boolean; age_minutes: number; created_by?: string;
  };
  type Me = { citizenid: string; callsign: string; grade: number; status?: string };
  // S8b：officers query 里的 office 快照（只读展示，权限仍由服务端判）。
  type OfficerOffice = { office_id?: number | string; branch?: string; agency?: string; rank_name?: string };
  type Officer = { citizenid: string; name?: string; grade?: number; office?: OfficerOffice | null };

  // Five pages. Sub-segments live inside each page; only the active one renders.
  type Page = 'dispatch' | 'person' | 'report' | 'case' | 'me';
  const PAGES: [Page, string][] = [
    ['dispatch', '调度'],
    ['person', '人车'],
    ['report', '文书'],
    ['case', '案件'],
    ['me', '我的'],
  ];

  const DB = 'police_mdt';

  type ReportTemplate = { id: string; label: string; title: string; body: string };
  type CitationTemplate = { id: string; label: string; reason: string };

  // MDT 内置模板：选中只做本地填充，用户仍可编辑，提交照旧走服务端校验。
  const REPORT_TEMPLATES: ReportTemplate[] = [
    {
      id: 'traffic_stop',
      label: '交通拦截',
      title: '交通拦截报告',
      body: '时间：\n地点：\n车牌 / 车辆：\n涉及人员：\n拦截经过：\n处置结果：',
    },
    {
      id: 'theft',
      label: '盗窃',
      title: '盗窃案件报告',
      body: '时间：\n地点：\n报案人 / 受害人：\n涉案财物：\n现场情况：\n调查经过：\n后续处理：',
    },
    {
      id: 'violence',
      label: '暴力事件',
      title: '暴力事件报告',
      body: '时间：\n地点：\n涉事人员：\n伤情 / 损失：\n事件经过：\n处置与缴获：',
    },
    {
      id: 'after_action',
      label: '尾声报告',
      title: '行动尾声报告',
      body: '行动名称：\n行动时间：\n参与单位：\n行动目标：\n行动经过：\n结果与后续：',
    },
  ];

  const CITATION_TEMPLATES: CitationTemplate[] = [
    { id: 'speeding', label: '超速', reason: '超速驾驶：在限速路段超过规定时速，违反交通法规。' },
    { id: 'red_light', label: '闯红灯', reason: '闯红灯：未按交通信号灯指示通行，违反交通法规。' },
    { id: 'illegal_parking', label: '非法停车', reason: '非法停车：在禁止停车区域停放车辆，妨碍交通通行。' },
    { id: 'disorderly', label: '扰乱秩序', reason: '扰乱秩序：在公共场所实施扰乱公共秩序的行为。' },
  ];

  let page = $state<Page>('dispatch');
  // 由 AppSurface 回写：'stack'=单列（手机），'grid'=并排（平板）
  let mode = $state<'stack' | 'grid'>('stack');
  // 右边那一栏选中的警情。手机不存在这一栏，所以它不影响手机的交互。
  let activeIncidentId = $state<number | null>(null);
  let dispatchSeg = $state<'units' | 'incidents'>('units');
  let personSeg = $state<'citizen' | 'vehicle'>('citizen');
  let reportSeg = $state<'arrest' | 'report' | 'citation' | 'evidence'>('arrest');
  let caseSeg = $state<'cases' | 'bolos' | 'warrants'>('cases');

  // 停在哪一页、选中哪条警情 —— 回吐给 Lua，agent 才能答"他在看哪条"。
  // 只报 page 与警情 id，不报搜索词、公民资料或案卷正文。
  $effect(() => {
    // 警情 id 只在调度页有意义：换到人车/文书页还报着它，会让人以为"他还在看那条警情"。
    const selected = page === 'dispatch' && activeIncidentId != null
      ? String(activeIncidentId)
      : null;
    reportAppState('police_mdt', page, selected);
  });

  // Per-dataset lazily loaded flags: entering a segment loads once, switching
  // back never re-queries (explicit refresh buttons still do).
  let loaded = $state<Record<string, boolean>>({});
  const inflight = new Set<string>();

  let units = $state<Unit[]>([]);
  let officers = $state<Officer[]>([]);
  let incidents = $state<Incident[]>([]);
  let drafts = $state<Draft[]>([]);
  let draftBusy = $state<number | null>(null);
  let confirmDiscard = $state<number | null>(null);

  // 右栏显示哪一单：默认第一张（打开详情无副作用，不像 Messages 会自动清未读）
  const callsignOf = (citizenid: string | null | undefined) => {
    if (!citizenid) return null;
    const unit = units.find((item) => item.citizenid === citizenid);
    return unit?.callsign || unit?.name || citizenid;
  };

  const selectedIncident = $derived(
    incidents.find((item) => item.id === activeIncidentId) ?? incidents[0] ?? null,
  );

  const officerByCitizen = $derived.by(() => {
    const map: Record<string, Officer> = {};
    for (const officer of officers) {
      if (officer?.citizenid) map[officer.citizenid] = officer;
    }
    return map;
  });

  // 有 office 快照就显示 agency · rank_name；没有则回退旧的 grade。
  function officerLabel(citizenid: string): string {
    const officer = officerByCitizen[citizenid];
    if (!officer) return '';
    const office = officer.office;
    if (office?.agency || office?.rank_name) {
      return [office.agency, office.rank_name].filter(Boolean).join(' · ');
    }
    return `职级 ${Number(officer.grade ?? 0)}`;
  }
  let loading = $state(false);
  let lastRefreshAt = $state('');
  let error = $state('');
  let notice = $state('');
  let backupBusy = $state(false);
  let backupCooldown = $state(0);
  let backupError = $state('');
  let backupTimer: ReturnType<typeof setInterval> | undefined;

  let citizenQuery = $state('');
  let vehicleQuery = $state('');
  let lookupRows = $state<Record<string, unknown>[]>([]);
  let lookupError = $state('');
  let auditRows = $state<Record<string, unknown>[]>([]);
  let auditError = $state('');
  let citationRows = $state<Record<string, unknown>[]>([]);
  let reportRows = $state<Record<string, unknown>[]>([]);
  let citationError = $state('');
  let citationForm = $state({ citizenid: '', amount: '500', reason: '', plate: '' });
  let reportForm = $state({ title: '', incident_id: '', case_id: '', citizenid: '', location: '', body: '' });
  let reportOpts = $state({
    evidence: false, evidence_label: '', evidence_description: '',
    bolo: false, bolo_kind: 'person', bolo_target: '', bolo_reason: '',
  });
  let reportSubmitting = $state(false);
  let reportError = $state('');
  let reportListError = $state('');
  let reportResult = $state<any>(null);
  // One key per open form. It is created before the first submit attempt and
  // only cleared after the server confirms success, so a double tap (or a
  // 警情时间：DB 给的是 ISO 原文（2026-10-26T09:43:42.000Z），直接把整串印在板上
  // 玩家/警员都读不出来。统一成"HH:MM · 3 分钟前"。
  function incidentTime(value: unknown): string {
    const clock = formatClock(value, 'mdt');
    const ago = formatAgo(value);
    return ago ? `${clock} · ${ago}` : clock;
  }

  // retry after a timeout) replays the same server-side intent instead of
  // creating a second report/citation. A failure keeps the key for the retry.
  let reportIdempotencyKey = $state('');

  let evidenceRows = $state<Record<string, unknown>[]>([]);
  let evidenceForm = $state({ label: '', description: '', incident_id: '', location: '' });
  let caseRows = $state<Record<string, unknown>[]>([]);
  let boloRows = $state<Record<string, unknown>[]>([]);
  let caseForm = $state({ title: '', summary: '' });
  let caseDetail = $state<any>(null);
  let caseDetailError = $state('');
  let boloForm = $state({ kind: 'person', target: '', reason: '' });
  let warrantRows = $state<Record<string, unknown>[]>([]);
  let arrestRows = $state<Record<string, unknown>[]>([]);
  let warrantForm = $state({ citizenid: '', reason: '' });
  let arrestForm = $state({ citizenid: '', incident_id: '', case_id: '', location: '', details: '' });

  let meInfo = $state<Me | null>(null);
  let meError = $state('');

  let arrestPick = $state('');
  let chargeRows = $state<Charge[]>([]);
  let chargesError = $state('');
  let selectedChargeIds = $state<string[]>([]);
  let arrestOpts = $state({
    create_citation: true, citation_pct: 100,
    create_evidence: false, evidence_label: '',
    bolo: false, bolo_kind: 'person', bolo_target: '',
    create_case: false,
    open_case: false,
  });
  let arrestSubmitting = $state(false);
  let arrestError = $state('');
  let arrestResult = $state<any>(null);
  let arrestIdempotencyKey = $state('');

  function newIdempotencyKey(): string {
    return (
      crypto.randomUUID?.() ??
      `${Date.now()}-${Math.random().toString(36).slice(2)}`
    );
  }

  const formatCharges = (raw: unknown): string => {
    if (Array.isArray(raw)) return raw.map((c: any) => c?.label ?? c?.id ?? '').filter(Boolean).join('、');
    if (typeof raw === 'string') {
      try {
        const parsed = JSON.parse(raw);
        if (Array.isArray(parsed)) return parsed.map((c: any) => c?.label ?? c?.id ?? '').filter(Boolean).join('、');
      } catch { /* plain text */ }
      return raw;
    }
    return String(raw ?? '');
  };

  // Person 查询分源展示：warrant / BOLO / 实时星级各自成组，旧 wants 不再渲染。
  const PERSON_GROUP_KEYS = new Set(['wants', 'warrants', 'bolo', 'active_wanted']);

  function personFields(row: Record<string, unknown>): [string, unknown][] {
    return Object.entries(row).filter(([key, value]) => (
      !PERSON_GROUP_KEYS.has(key) && value !== null && value !== undefined && value !== ''
    ));
  }

  function asList(value: unknown): unknown[] {
    return Array.isArray(value) ? value : [];
  }

  function describeItem(item: unknown): string {
    if (item === null || item === undefined) return '';
    if (typeof item !== 'object') return String(item);
    if (Array.isArray(item)) return item.map(describeItem).filter(Boolean).join('、');
    return Object.entries(item as Record<string, unknown>)
      .filter(([, value]) => value !== null && value !== undefined && value !== '' && typeof value !== 'object')
      .map(([key, value]) => `${key}: ${String(value)}`)
      .join(' · ');
  }

  function wantedStars(value: unknown): string {
    const stars = Math.max(0, Math.min(5, Math.floor(Number(value) || 0)));
    return '★'.repeat(stars) + '☆'.repeat(5 - stars);
  }

  // justice_verdict 由服务端写成 JSON；解析失败时原样显示，绝不吞掉判词。
  function verdictText(raw: unknown): string {
    if (raw === null || raw === undefined || raw === '') return '';
    const text = typeof raw === 'string' ? raw : '';
    let parsed: any = raw;
    if (typeof raw === 'string') {
      try { parsed = JSON.parse(raw); } catch { return text; }
    }
    if (!parsed || typeof parsed !== 'object') return text || String(raw);
    const parts: string[] = [];
    if (parsed.finalMinutes !== undefined && parsed.finalMinutes !== null) {
      parts.push(`刑期 ${Number(parsed.finalMinutes) || 0} 分钟`);
    }
    if (parsed.fine !== undefined && parsed.fine !== null) {
      parts.push(`罚款 $${Number(parsed.fine) || 0}`);
    }
    if (parsed.mode) {
      parts.push(parsed.mode === 'trial' ? '庭审（trial）'
        : parsed.mode === 'plea' ? '认罪协商（plea）' : String(parsed.mode));
    }
    return parts.length ? parts.join(' · ') : (text || JSON.stringify(parsed));
  }

  const statusLabel: Record<string, string> = {
    off_duty: '10-7 下班', available: '10-8 在勤', busy: '10-6 忙碌',
    assigned: '已派单', enroute: '前往中', on_scene: '现场', unavailable: '不可用',
  };

  // FIT-04: one stable snake_case -> Chinese table shared by every MDT action
  // and query error. Unknown codes fall back to the raw code (never swallowed),
  // so a new server rejection is visible until it gets a translation.
  const ERROR_TEXT: Record<string, string> = {
    not_police: '仅限警察使用',
    not_on_duty: '请先上班（10-8 在勤）',
    rank_too_low: '职级不足',
    forbidden: '无权限执行该操作',
    unknown_capability: '无权限执行该操作',
    cooldown: '支援请求冷却中（60 秒），请稍后再试',
    limit: '同时最多 2 个 NPC 支援单位，请等待现有单位结束',
    global_limit: '全服支援单位已达上限，请稍后重试',
    in_progress: '该提交正在处理中，请勿重复点击',
    invalid_idempotency_key: '提交标识无效，请刷新后重试',
    invalid_transition: '警情状态已变化，请刷新后重试',
    incident_not_found: '警情不存在或已归档',
    not_assigned: '你尚未被分配到该警情（需先派单/到场）',
    not_on_scene: '到场后才能清场',
    not_primary: '由现场负责人清场',
    already_joined: '你已经在这张单上',
    incident_closed: '该警情已归档',
    too_far: '距离太远，无法执行（到场需靠近现场，上铐/拘捕需 5 米内）',
    bad_nonce: '到场凭证失效，请稍后自动重试',
    incident_has_no_coords: '该警情没有坐标，无法领路',
    invalid_incident: '警情编号无效',
    already_jailed: '目标已在服刑',
    not_handcuffed: '目标没有上铐/倒地，先 /cuff',
    target_not_cuffed: '目标没有上铐/倒地，先 /cuff',
    case_forbidden: '创建案件需要 Sergeant+',
    audit_unavailable: '审计不可用，请稍后重试',
    db_error: '数据库错误，请重试',
    timeout: '请求超时，请重试',
    rate_limited: '请求过于频繁，请稍后重试',
    no_response: '服务端无响应，请重试',
    bad_request: '请求参数无效，请刷新后重试',
    resource_stopped: '手机资源已重启，请重新打开',
    query_failed: '查询失败，请重试',
    action_failed: '操作失败，请重试',
    export_error: '服务端处理异常，请稍后重试',
    action_rejected: '服务端拒绝：请检查权限与状态',
    action_not_found: 'MDT 未注册该动作',
    app_forbidden: '无权限使用 MDT（需在勤警察）',
    player_not_found: '角色尚未加载',
    player_not_ready: '角色还在加载，稍等一下',
    invalid_message: '请填写警情通报内容',
    invalid_status: '状态无效',
    invalid_disposition: '清场处置无效',
    invalid_params: '参数无效',
    invalid_case: '案件 id 无效',
    invalid_unit: '单位无效',
    invalid_citizen: '目标 citizenid 无效',
    invalid_amount: '金额无效（1–50000）',
    invalid_reason: '原因至少 3 字',
    invalid_title: '标题至少 3 字（≤160 字）',
    invalid_body: '正文至少 10 字（≤4000 字）',
    invalid_label: '证据名称至少 3 字',
    invalid_evidence_label: '证据名称至少 3 字',
    invalid_bolo_kind: 'BOLO 类型无效',
    invalid_bolo_target: 'BOLO 目标不能为空',
    invalid_kind: 'BOLO 类型无效',
    invalid_target: 'BOLO 目标不能为空',
    invalid_warrant: '搜查令 id 无效',
    not_pending: '该搜查令已处理，无法重复裁决',
    missing_case: '证据必须关联警情、报告或案件',
    invalid_charges: '罪名无效或超过 8 条',
    invalid_charge: '罪名无效',
    invalid_case_combination: '不能同时关联已有案件并新建案件',
    bolo_forbidden: 'BOLO 需要 Sergeant+（警长及以上）',
    case_not_found: '案件不存在',
    citizen_not_found: '目标公民不存在',
    citizen_offline: '目标已离线',
    target_unavailable: '目标或你的角色尚未加载',
    jail_failed: '送监失败，已回滚记录',
    case_create_failed: '案件创建失败，已回滚逮捕记录',
    open_case_failed: '案件打开失败，已回滚逮捕记录',
    duty_failed: '上班/下班状态切换失败，请重试',
    not_found: '记录不存在',
    not_owner: '无权操作该记录',
    insufficient_funds: '余额不足',
    rejected: '服务端拒绝：请检查权限与参数',
    unavailable: '服务暂不可用，请稍后重试',
  };

  function errorText(code: unknown): string {
    const key = String(code ?? '');
    return ERROR_TEXT[key] ?? (key || '提交失败');
  }

  // Existing call-site names kept as aliases; both resolve to the one table.
  const backupErrorFor = errorText;
  const reportErrorFor = errorText;

  // Closed calls never reach the dispatch queue; the label still documents the
  // server-side dispositions so a stale/legacy row is not shown as a raw enum.
  const dispositionLabel: Record<string, string> = {
    cleared: '清场归档', cancelled: '取消', false_alarm: '误报',
    stale: '超时归档', arrest: '逮捕归档',
  };

  const me = $derived(units.find((u) => u.citizenid === $playerData.citizenid));
  const myStatus = $derived(me?.status ?? meInfo?.status ?? 'off_duty');
  const openIncidents = $derived(incidents.filter((i) => i.status !== 'closed' && i.status !== 'cleared').length);
  const isLieutenant = $derived(Number(meInfo?.grade ?? 0) >= 3);
  const selectedCharges = $derived(chargeRows.filter((c) => selectedChargeIds.includes(String(c.id))));
  const chargeMinutes = $derived(selectedCharges.reduce((sum, c) => sum + Number(c.minutes || 0), 0));
  const chargeFine = $derived(selectedCharges.reduce((sum, c) => sum + Number(c.fine || 0), 0));
  const citationLow = $derived(Math.ceil(chargeFine * 0.8));
  const citationHigh = $derived(Math.floor(chargeFine * 1.2));
  const citationAmount = $derived(
    Math.min(citationHigh, Math.max(citationLow, Math.floor((chargeFine * arrestOpts.citation_pct) / 100))),
  );

  async function refresh() {
    loading = true;
    error = '';
    try {
      const [u, i, d, o] = await Promise.all([
        queryApp(DB, 'units'),
        queryApp(DB, 'incidents'),
        queryApp(DB, 'drafts'),
        queryApp(DB, 'officers'),
      ]);
      if (u?.success) units = u.data?.rows ?? [];
      else error = errorText(u?.error ?? 'units_failed');
      if (i?.success) incidents = i.data?.rows ?? [];
      else error = error || errorText(i?.error ?? 'incidents_failed');
      // 草稿箱读失败不覆盖主列表的错误：它只是辅助面
      if (d?.success) drafts = d.data?.rows ?? [];
      // office 快照同样是辅助面：查失败只丢这一列，不影响单位/警情主列表。
      if (o?.success) officers = o.data?.rows ?? [];
    } finally {
      loading = false;
      lastRefreshAt = new Date().toLocaleTimeString('zh-CN', { hour12: false });
    }
  }

  // Load a dataset at most once unless the user explicitly refreshes it.
  async function ensure(key: string, load: () => Promise<unknown>) {
    if (loaded[key] || inflight.has(key)) return;
    inflight.add(key);
    try {
      await load();
      loaded[key] = true;
    } finally {
      inflight.delete(key);
    }
  }

  // agent / 调试用的确定性跳页：/phoneui police_mdt case → phone:navigate{app,tab}
  // 打开时先看有没有人点名叫我去哪一页（导航消息在挂载前就发了）
  onMount(() => {
    const wanted = get(pendingNavTab);
    if (!wanted) return;
    pendingNavTab.set(null);
    if (wanted === 'units' || wanted === 'incidents') {
      void openPage('dispatch').then(() => openDispatchSeg(wanted));
      return;
    }
    if (wanted === 'dispatch' || wanted === 'person' || wanted === 'report' || wanted === 'case' || wanted === 'me') {
      void openPage(wanted);
    }
  });

  registerNuiEvent('phone:navigate', (data) => {
    if (data?.app !== 'police_mdt') return;
    const target = data?.tab;
    // 两个段名单独放行：agent 想看的往往是"接警列表"而不是"单位"那一屏。
    if (target === 'units' || target === 'incidents') {
      void openPage('dispatch').then(() => openDispatchSeg(target));
      return;
    }
    if (target === 'dispatch' || target === 'person' || target === 'report' || target === 'case' || target === 'me') {
      void openPage(target);
    }
  });

  async function openPage(next: Page) {
    page = next;
    if (next === 'dispatch') await ensure('dispatch', refresh);
    else if (next === 'report') await ensureReport(reportSeg);
    else if (next === 'case') await ensureCase(caseSeg);
    else if (next === 'me') await ensureMe();
  }

  async function openDispatchSeg(next: 'units' | 'incidents') {
    if (dispatchSeg !== next) dispatchSeg = next;
    await ensure('dispatch', refresh);
  }

  function openPersonSeg(next: 'citizen' | 'vehicle') {
    if (personSeg === next) return;
    personSeg = next;
    lookupRows = [];
    lookupError = '';
  }

  async function ensureReport(which: 'arrest' | 'report' | 'citation' | 'evidence') {
    if (which === 'arrest') await ensure('report:arrest', () => Promise.all([loadCharges(), loadArrests()]));
    else if (which === 'report') await ensure('report:submit', loadReports);
    else if (which === 'citation') await ensure('report:citation', loadCitations);
    else await ensure('report:evidence', loadEvidence);
  }

  async function openReportSeg(next: 'arrest' | 'report' | 'citation' | 'evidence') {
    if (reportSeg !== next) reportSeg = next;
    await ensureReport(next);
  }

  async function ensureCase(which: 'cases' | 'bolos' | 'warrants') {
    if (which === 'cases') await ensure('case:list', loadCases);
    else if (which === 'bolos') await ensure('case:bolos', loadBolos);
    else await ensure('case:warrants', loadWarrants);
  }

  async function openCaseSeg(next: 'cases' | 'bolos' | 'warrants') {
    if (caseSeg !== next) caseSeg = next;
    await ensureCase(next);
  }

  async function loadMe() {
    meError = '';
    const res = await queryApp(DB, 'me', {});
    if (res?.success) {
      const rows = res.data?.rows ?? [];
      meInfo = (rows[0] as Me | undefined) ?? null;
    } else {
      meError = errorText(res?.error ?? 'me_failed');
    }
  }

  async function ensureMe() {
    await ensure('me', loadMe);
    // 审计：仅 Lieutenant+（grade >= 3）加载与渲染。
    if (Number(meInfo?.grade ?? 0) >= 3) await ensure('audit', loadAudit);
  }

  async function setStatus(status: string) {
    const res = await appAction(DB, 'set_status', { status });
    notice = res?.success ? `状态已切换：${statusLabel[status] ?? status}` : `失败：${errorText(res?.error ?? 'unknown')}`;
    if (res?.success && meInfo) meInfo = { ...meInfo, status };
    await refresh();
  }

  async function assign(incident: Incident, unit: Unit) {
    const res = await appAction(DB, 'assign', { incident_id: incident.id, citizenid: unit.citizenid });
    notice = res?.success ? `已派 ${unit.callsign || unit.name} → #${incident.id}` : `派单失败：${errorText(res?.error ?? 'unknown')}`;
    await refresh();
  }

  // 采纳 = draft → open：服务端裁决（状态机 + 审计），前端只刷新
  async function adoptDraft(draft: Draft) {
    if (draftBusy !== null) return;
    draftBusy = draft.id;
    try {
      const res = await appAction(DB, 'adopt_draft', { incident_id: draft.id });
      notice = res?.success ? `草稿 #${draft.id} 已上板` : `采纳失败：${errorText(res?.error ?? 'unknown')}`;
      confirmDiscard = null;
      await refresh();
    } finally {
      draftBusy = null;
    }
  }

  // 丢弃不可逆：先要一次确认再发（服务端还要求 grade >= 2）
  async function discardDraft(draft: Draft) {
    if (confirmDiscard !== draft.id) { confirmDiscard = draft.id; return; }
    if (draftBusy !== null) return;
    draftBusy = draft.id;
    try {
      const res = await appAction(DB, 'discard_draft', { incident_id: draft.id });
      notice = res?.success ? `草稿 #${draft.id} 已丢弃` : `丢弃失败：${errorText(res?.error ?? 'unknown')}`;
      confirmDiscard = null;
      await refresh();
    } finally {
      draftBusy = null;
    }
  }

  async function clearIncident(incident: Incident) {
    const res = await appAction(DB, 'clear', { incident_id: incident.id, status: 'cleared', disposition: 'cleared' });
    notice = res?.success ? `警情 #${incident.id} 已清场` : `清场失败：${errorText(res?.error ?? 'unknown')}`;
    await refresh();
  }

  // 调度页「请求支援」：服务端裁决权限/冷却/上限，前端只做展示与本地冷却倒计时。
  function startBackupCooldown() {
    backupCooldown = 60;
    if (backupTimer) clearInterval(backupTimer);
    backupTimer = setInterval(() => {
      backupCooldown = Math.max(0, backupCooldown - 1);
      if (backupCooldown === 0 && backupTimer) {
        clearInterval(backupTimer);
        backupTimer = undefined;
      }
    }, 1000);
  }

  async function requestBackup() {
    if (backupBusy || backupCooldown > 0) return;
    backupBusy = true;
    backupError = '';
    const res = await appAction(DB, 'request_backup', {});
    backupBusy = false;
    if (!res?.success) {
      notice = '';
      backupError = backupErrorFor(res?.error ?? 'action_failed');
      return;
    }
    const requestId = res.data?.request_id ?? '—';
    notice = `支援已派出（#${requestId}）`;
    startBackupCooldown();
  }

  async function lookup(kind: 'citizen' | 'vehicle') {
    lookupRows = [];
    lookupError = '';
    const params = kind === 'citizen' ? { citizenid: citizenQuery.trim() } : { plate: vehicleQuery.trim() };
    const res = await queryApp(DB, kind, params);
    if (res?.success) lookupRows = res.data?.rows ?? [];
    else lookupError = errorText(res?.error ?? 'not_found');
  }

  async function loadCitations() {
    citationError = '';
    const res = await queryApp(DB, 'citations', {});
    if (res?.success) citationRows = res.data?.rows ?? [];
    else citationError = errorText(res?.error ?? 'citation_view_denied');
  }

  async function issueCitation() {
    const res = await appAction(DB, 'issue_citation', {
      citizenid: citationForm.citizenid.trim(),
      amount: Number(citationForm.amount),
      reason: citationForm.reason.trim(),
      plate: citationForm.plate.trim(),
    });
    notice = res?.success ? '罚单已开具并通知当事人' : `开单失败：${errorText(res?.error ?? 'unknown')}`;
    if (res?.success) citationForm.reason = '';
    await loadCitations();
  }

  async function loadReports() {
    reportListError = '';
    const res = await queryApp(DB, 'reports', {});
    if (res?.success) reportRows = res.data?.rows ?? [];
    else reportListError = reportErrorFor(res?.error ?? 'report_view_denied');
  }

  // NPC callouts reuse the normal incident row. `GetIncidents` predates the
  // npc_template column, so the server also prefixes the title with [NPC];
  // accepting either keeps the tag working without a second query.
  function isNpcIncident(incident: Incident): boolean {
    return Boolean(incident.npc_template) || (incident.title ?? '').startsWith('[NPC]');
  }

  function incidentTitle(incident: Incident): string {
    return (incident.title ?? '').replace(/^\[NPC\]\s*/, '');
  }

  function applyReportIncident(incidentId: string) {    reportForm.incident_id = incidentId;
    if (!incidentId || reportForm.location.trim()) return;
    const incident = incidents.find((i) => String(i.id) === incidentId);
    const coords = [incident?.x, incident?.y, incident?.z].map(Number);
    if (coords.every((n) => Number.isFinite(n))) {
      reportForm.location = coords.map((n) => n.toFixed(1)).join(', ');
    }
  }

  // 模板只填充开头，已有正文保留在模板之后，最终内容仍由用户确认。
  function applyReportTemplate(templateId: string) {
    const template = REPORT_TEMPLATES.find((t) => t.id === templateId);
    if (!template) return;
    if (!reportForm.title.trim()) reportForm.title = template.title;
    if (!reportForm.body.trim()) reportForm.body = template.body;
    else if (!reportForm.body.startsWith(template.body)) {
      reportForm.body = `${template.body}\n\n${reportForm.body}`;
    }
  }

  function applyArrestTemplate(templateId: string) {
    const template = REPORT_TEMPLATES.find((t) => t.id === templateId);
    if (!template) return;
    const heading = `【${template.label}】\n${template.body}`;
    if (!arrestForm.details.trim()) arrestForm.details = heading;
    else if (!arrestForm.details.startsWith(heading)) {
      arrestForm.details = `${heading}\n\n${arrestForm.details}`;
    }
  }

  function applyCitationTemplate(templateId: string) {
    const template = CITATION_TEMPLATES.find((t) => t.id === templateId);
    if (!template) return;
    citationForm.reason = template.reason;
  }

  async function createReport() {
    reportError = '';
    reportResult = null;
    const title = reportForm.title.trim();
    const body = reportForm.body.trim();
    if (!title) { reportError = '请填写标题'; return; }
    if (title.length < 3) { reportError = '标题至少 3 字'; return; }
    if (body.length < 10) { reportError = '正文至少 10 字'; return; }
    if (reportOpts.evidence && reportOpts.evidence_label.trim().length < 3) {
      reportError = '证据名称至少 3 字'; return;
    }
    if (reportOpts.bolo && !reportOpts.bolo_target.trim()) {
      reportError = 'BOLO 目标不能为空'; return;
    }
    if (!reportIdempotencyKey) reportIdempotencyKey = newIdempotencyKey();
    reportSubmitting = true;
    const res = await appAction(DB, 'report_submit', {
      title,
      body,
      citizenid: reportForm.citizenid.trim() || undefined,
      incident_id: reportForm.incident_id ? Number(reportForm.incident_id) : undefined,
      case_id: reportForm.case_id ? Number(reportForm.case_id) : undefined,
      location: reportForm.location.trim() || undefined,
      evidence: reportOpts.evidence,
      evidence_label: reportOpts.evidence ? reportOpts.evidence_label.trim() : undefined,
      evidence_description: reportOpts.evidence ? reportOpts.evidence_description.trim() : undefined,
      bolo: reportOpts.bolo,
      bolo_kind: reportOpts.bolo ? reportOpts.bolo_kind : undefined,
      bolo_target: reportOpts.bolo ? reportOpts.bolo_target.trim() : undefined,
      bolo_reason: reportOpts.bolo ? reportOpts.bolo_reason.trim() : undefined,
      idempotency_key: reportIdempotencyKey,
    });
    reportSubmitting = false;
    if (!res?.success) {
      reportError = reportErrorFor(res?.error);
      return;
    }
    reportResult = res.data ?? {};
    reportIdempotencyKey = '';
    notice = `报告 #${reportResult.report_id ?? '—'}`;
    reportForm = { title: '', incident_id: '', case_id: '', citizenid: '', location: '', body: '' };
    reportOpts = {
      evidence: false, evidence_label: '', evidence_description: '',
      bolo: false, bolo_kind: 'person', bolo_target: '', bolo_reason: '',
    };
    await Promise.all([loadReports(), loadBolos()]);
  }

  async function loadWarrants() {
    const res = await queryApp(DB, 'warrants', {});
    if (res?.success) warrantRows = res.data?.rows ?? [];
  }

  async function requestWarrant() {
    const res = await appAction(DB, 'request_warrant', {
      citizenid: warrantForm.citizenid.trim(), reason: warrantForm.reason.trim(),
    });
    notice = res?.success ? '搜查令已提交审批' : `失败：${errorText(res?.error ?? 'unknown')}`;
    if (res?.success) { warrantForm.citizenid = ''; warrantForm.reason = ''; }
    await loadWarrants();
  }

  async function decideWarrant(row: Record<string, unknown>, approve: boolean) {
    const res = await appAction(DB, 'decide_warrant', {
      warrant_id: Number(row.id), approve,
    });
    notice = res?.success ? (approve ? '已批准' : '已驳回') : `失败：${errorText(res?.error ?? 'unknown')}`;
    await loadWarrants();
  }

  async function loadArrests() {
    const res = await queryApp(DB, 'arrests', {});
    if (res?.success) arrestRows = res.data?.rows ?? [];
  }

  // P3-3：把刚才盘过的那个人直接带进逮捕表单
  async function fillFromInspection() {
    const res = await queryApp(DB, 'last_inspection', {});
    if (!res?.success) {
      notice = `取盘查记录失败：${errorText(res?.error ?? 'unknown')}`;
      return;
    }
    const data = res.data ?? {};
    if (data.empty || !data.citizenid) {
      notice = '最近没有盘查记录（先用靶心查证件 / 酒测 / 药检）';
      return;
    }
    arrestForm.citizenid = data.citizenid;
    const bits: string[] = [];
    if (data.alcohol) bits.push(`酒精 ${Number(data.alcohol.value ?? 0).toFixed(2)}`);
    if (data.drug) bits.push(`药检 ${String(data.drug.label ?? '-')}`);
    notice = `已带入 ${data.name || data.citizenid}${bits.length ? '｜' + bits.join(' · ') : ''}`;
  }

  async function loadCharges() {
    chargesError = '';
    const res = await queryApp(DB, 'charges');
    if (res?.success) chargeRows = res.data?.rows ?? [];
    else chargesError = errorText(res?.error ?? 'charges_failed');
  }

  function toggleCharge(id: number | string) {
    const key = String(id);
    selectedChargeIds = selectedChargeIds.includes(key)
      ? selectedChargeIds.filter((x) => x !== key)
      : [...selectedChargeIds, key];
  }

  function applyIncidentPick() {
    if (!arrestPick) return;
    arrestForm.incident_id = arrestPick;
    const incident = incidents.find((i) => String(i.id) === arrestPick);
    const coords = [incident?.x, incident?.y, incident?.z].map(Number);
    if (coords.every((n) => Number.isFinite(n))) {
      arrestForm.location = coords.map((n) => n.toFixed(1)).join(', ');
    }
  }

  async function submitArrest() {
    arrestError = '';
    arrestResult = null;
    if (!arrestForm.citizenid.trim()) { arrestError = '请填写目标 citizenid'; return; }
    if (selectedChargeIds.length === 0) { arrestError = '请至少选择一条罪名'; return; }
    if (!arrestIdempotencyKey) arrestIdempotencyKey = newIdempotencyKey();
    arrestSubmitting = true;
    const res = await appAction(DB, 'arrest_submit', {
      citizenid: arrestForm.citizenid.trim(),
      charge_ids: selectedChargeIds,
      incident_id: arrestForm.incident_id ? Number(arrestForm.incident_id) : undefined,
      case_id: arrestForm.case_id ? Number(arrestForm.case_id) : undefined,
      location: arrestForm.location.trim() || undefined,
      details: arrestForm.details.trim() || undefined,
      create_citation: arrestOpts.create_citation,
      citation_amount: arrestOpts.create_citation ? citationAmount : undefined,
      create_evidence: arrestOpts.create_evidence,
      evidence_label: arrestOpts.create_evidence ? arrestOpts.evidence_label.trim() : undefined,
      bolo: arrestOpts.bolo,
      bolo_kind: arrestOpts.bolo ? arrestOpts.bolo_kind : undefined,
      bolo_target: arrestOpts.bolo ? arrestOpts.bolo_target.trim() : undefined,
      create_case: arrestOpts.create_case,
      open_case: arrestOpts.open_case,
      idempotency_key: arrestIdempotencyKey,
    });
    arrestSubmitting = false;
    if (!res?.success) {
      arrestError = errorText(res?.error ?? 'arrest_failed');
      return;
    }
    arrestResult = res.data ?? {};
    arrestIdempotencyKey = '';
    notice = `逮捕已提交：报告 #${arrestResult.report_id ?? '—'}`;
    selectedChargeIds = [];
    arrestForm.citizenid = '';
    arrestForm.details = '';
    arrestForm.incident_id = '';
    arrestForm.case_id = '';
    arrestForm.location = '';
    arrestOpts.create_evidence = false;
    arrestOpts.evidence_label = '';
    arrestOpts.create_case = false;
    arrestOpts.open_case = false;
    arrestPick = '';
    await Promise.all([loadArrests(), refresh()]);
  }

  async function loadCases() {
    const res = await queryApp(DB, 'cases', {});
    if (res?.success) caseRows = res.data?.rows ?? [];
  }

  async function openCase(id: number) {
    caseDetail = null;
    caseDetailError = '';
    const res = await queryApp(DB, 'case_detail', { case_id: id });
    if (res?.success && res.data?.rows?.length) caseDetail = res.data.rows[0];
    else caseDetailError = errorText(res?.error ?? 'not_found');
  }

  async function createCase() {
    const res = await appAction(DB, 'create_case', {
      title: caseForm.title.trim(), summary: caseForm.summary.trim(),
    });
    notice = res?.success ? `案件已建立：${res.data?.case_no ?? ''}` : `失败：${errorText(res?.error ?? 'unknown')}`;
    if (res?.success) { caseForm.title = ''; caseForm.summary = ''; }
    await loadCases();
  }

  async function loadBolos() {
    const res = await queryApp(DB, 'bolos');
    if (res?.success) boloRows = res.data?.rows ?? [];
  }

  async function createBolo() {
    const res = await appAction(DB, 'create_bolo', {
      kind: boloForm.kind, target: boloForm.target.trim(), reason: boloForm.reason.trim(),
    });
    notice = res?.success ? 'BOLO 已发布' : `失败：${errorText(res?.error ?? 'unknown')}`;
    if (res?.success) { boloForm.target = ''; boloForm.reason = ''; }
    await loadBolos();
  }

  async function loadEvidence() {
    const res = await queryApp(DB, 'evidence', {});
    if (res?.success) evidenceRows = res.data?.rows ?? [];
  }

  async function registerEvidence() {
    const res = await appAction(DB, 'register_evidence', {
      label: evidenceForm.label.trim(),
      description: evidenceForm.description.trim(),
      incident_id: evidenceForm.incident_id ? Number(evidenceForm.incident_id) : undefined,
      location: evidenceForm.location.trim(),
    });
    notice = res?.success ? `证据已登记：${res.data?.exhibit_no ?? ''}` : `登记失败：${errorText(res?.error ?? 'unknown')}`;
    if (res?.success) { evidenceForm.label = ''; evidenceForm.description = ''; }
    await loadEvidence();
  }

  async function showChain(row: Record<string, unknown>) {
    const res = await queryApp(DB, 'evidence_chain', { evidence_id: Number(row.id) });
    const steps = res?.success ? (res.data?.rows ?? []) : [];
    notice = steps.length
      ? `#${row.exhibit_no} 保管链：` + steps.map((s: any) => `${s.action}@${s.created_at}`).join(' → ')
      : '暂无保管链记录';
  }

  async function loadAudit() {
    auditError = '';
    const res = await queryApp(DB, 'audit');
    if (res?.success) auditRows = res.data?.rows ?? [];
    else auditError = errorText(res?.error ?? 'audit_forbidden');
  }

  // 申领：服务端 assign + enroute + 推路线，一步到位。客户端不自己画路线，
  // 因为"被派到就出发"的路线由服务端推（同一份逻辑覆盖手机、控制台、NPC 派单）。
  async function claimIncident(incident: Incident) {
    const res = await appAction(DB, 'claim', { incident_id: incident.id });
    notice = res?.success
      ? `#${incident.id} 已接手（${res?.data?.role === 'support' ? '支援' : '负责'}）· 路线自动规划`
      : `申领失败：${errorText(res?.error ?? 'unknown')}`;
    await refresh();
  }

  // 自动检测失灵时的人工补录：服务端仍按 ped 坐标校验
  async function manualArrive(incident: Incident) {
    const res = await appAction(DB, 'arrive_manual', { incident_id: incident.id });
    notice = res?.success ? `#${incident.id} 已补录到场` : `补录失败：${errorText(res?.error ?? 'unknown')}`;
    await refresh();
  }

  onMount(() => {
    void openPage('dispatch');
    return () => { if (backupTimer) clearInterval(backupTimer); };
  });
</script>

{#snippet incidentActions(incident: Incident)}
  {#if incident.actions?.claim?.allowed}
    <button class="step" onclick={() => claimIncident(incident)}>
      {incident.actions.claim.label === 'join' ? '加入' : '前往'}
    </button>
  {:else if incident.actions?.claim?.reason}
    <button class="step" disabled title={errorText(incident.actions.claim.reason)}>前往</button>
  {/if}
  {#if incident.actions?.clear?.allowed}
    <button class="clear" onclick={() => clearIncident(incident)}>清场</button>
  {:else if incident.actions?.clear?.reason}
    <button class="clear" disabled title={errorText(incident.actions.clear.reason)}>清场</button>
  {/if}
  {#if incident.status === 'enroute' && incident.primary === $playerData.citizenid}
    <button class="ghost" title="自动检测失灵时用，服务端仍会校验距离"
      onclick={() => manualArrive(incident)}>补录到场</button>
  {/if}
{/snippet}

<div class="mdt" class:mdt-split={page === 'dispatch'}>

{#snippet draftRow(draft: Draft, review: boolean)}
  <div class="draft" class:review>
    <div class="row">
      <div class="dmain">
        <b>#{draft.id} [{draft.code}] {draft.title}</b>
        <p class="muted">P{draft.priority} · {draft.age_minutes} 分钟前 · 未上板</p>
      </div>
      <span class="conf" class:ok={!review} class:warn={review}>{review ? '需核对' : '可采纳'}</span>
    </div>
    {#if draft.description}<p class="desc">{draft.description}</p>{/if}
    <div class="btns">
      <button class:primary={!review} disabled={draftBusy === draft.id} onclick={() => adoptDraft(draft)}>
        {draftBusy === draft.id ? '采纳中…' : review ? '仍然采纳' : '采纳'}
      </button>
      <button class="ghost" disabled={draftBusy === draft.id} onclick={() => discardDraft(draft)}>
        {confirmDiscard === draft.id ? '确认丢弃？' : '丢弃'}
      </button>
    </div>
  </div>
{/snippet}

  <header class="mdt-head">
    <div>
      <h2>🛡️ Police MDT</h2>
      <p class="sub">{me ? `${me.callsign || '—'} · ${me.dept}` : (meInfo ? `${meInfo.callsign || '—'} · 在勤` : '未在勤')}</p>
    </div>
    <span class="status-pill" class:on={myStatus === 'available'}>{statusLabel[myStatus] ?? myStatus}</span>
  </header>

  <nav class="tabs">
    {#each PAGES as [id, label]}
      <button class:active={page === id} onclick={() => openPage(id)}>{label}</button>
    {/each}
  </nav>

  {#if error}<p class="err">{error}</p>{/if}
  {#if notice}<p class="notice">{notice}</p>{/if}

  {#if page === 'dispatch'}
    <div class="dispatch">
      <!-- 手机上这两颗是「切换 pane」，平板上两栏已经并排，切换没有意义 -->
      {#if mode !== 'grid'}
        <nav class="tabs sub-tabs">
          <button class:active={dispatchSeg === 'units'} onclick={() => openDispatchSeg('units')}>单位</button>
          <button class:active={dispatchSeg === 'incidents'} onclick={() => openDispatchSeg('incidents')}>接警</button>
        </nav>
      {/if}

      <AppSurface
        spec={DISPATCH_PANES}
        activePane={dispatchSeg === 'units' ? 'units' : 'incidents'}
        bind:mode
      >
        <Pane id="units">
          <section class="card">
            <div class="row">
              <div>
                <h3>请求支援</h3>
                <p class="muted">派出 1 辆警车 + 2 名 NPC 警员；同时最多 2 个单位。</p>
              </div>
              <button class="submit" onclick={requestBackup} disabled={backupBusy || backupCooldown > 0}>
                {backupBusy ? '请求中…' : backupCooldown > 0 ? `冷却 ${backupCooldown}s` : '请求支援'}
              </button>
            </div>
            {#if backupError}<p class="err">{backupError}</p>{/if}
          </section>

          <section class="card">
            <h3>在勤单位</h3>
            {#if units.length === 0}<p class="empty">暂无在勤单位</p>{/if}
            {#each units as unit}
              <div class="row">
                <div>
                  <b>{unit.callsign || unit.name || unit.citizenid}</b>
                  <p class="muted">
                    {unit.name} · {unit.dept}{#if officerLabel(unit.citizenid)}<span class="officer-office"> · {officerLabel(unit.citizenid)}</span>{/if}
                  </p>
                </div>
                <span class="tag">{statusLabel[unit.status] ?? unit.status}</span>
              </div>
            {/each}
            <button class="refresh" onclick={refresh} disabled={loading}>刷新</button>
          </section>
        </Pane>

        <Pane id="incidents">
          <div class="row" style="margin-bottom: 8px;">
            <span class="muted">
              列表不会自动刷新{lastRefreshAt ? ` · 上次 ${lastRefreshAt}` : ''}
            </span>
            <button class="refresh" class:busy={loading} onclick={refresh} aria-busy={loading}>
              {loading ? '刷新中…' : '刷新'}
            </button>
          </div>


          {#if drafts.length > 0 || loaded['dispatch']}
            <section class="card drafts">
              <h3>📝 草稿箱 <span class="tag">{drafts.length} 待采纳</span></h3>
              <p class="hint">agent 解析结果，未上板、不响铃；采纳后才进入接警。</p>

              {#each [{ key: 'ok', review: false, label: '可采纳' }, { key: 'warn', review: true, label: '需核对' }] as lane (lane.key)}
                {@const rows = drafts.filter((d) => d.review === lane.review)}
                {#if rows.length > 0}
                  <div class="lane"><span>{lane.label}</span><span>{rows.length}</span></div>
                  {#each rows as draft (draft.id)}
                    {@render draftRow(draft, lane.review)}
                  {/each}
                {/if}
              {/each}

              {#if drafts.length === 0}
                <p class="empty">暂无待采纳草稿</p>
              {/if}
            </section>
          {/if}

          <section class="card">
            <h3>接警</h3>
            {#if incidents.length === 0}<p class="empty">暂无警情</p>{/if}
            {#each incidents as incident}
              <div
                class="incident"
                class:sel={incident.id === selectedIncident?.id}
                onclick={() => (activeIncidentId = incident.id)}
              >
                <div class="row">
                  <div>
                    <b>#{incident.id} [{incident.code}] {incidentTitle(incident)}</b>
                    {#if isNpcIncident(incident)}<span class="tag npc">NPC</span>{/if}
                    <p class="muted">P{incident.priority} · {statusLabel[incident.status] ?? incident.status}{incident.disposition ? ` · ${dispositionLabel[incident.disposition] ?? incident.disposition}` : ''} · {incidentTime(incident.created_at)}</p>
                  </div>
                  <div class="actions">{@render incidentActions(incident)}</div>
                </div>
                {#if incident.description}<p class="desc">{incident.description}</p>{/if}
                <div class="assign-row">
                  <select id={`unit-${incident.id}`}>
                    {#each units as unit}<option value={unit.citizenid}>{unit.callsign || unit.name || unit.citizenid}</option>{/each}
                  </select>
                  <button onclick={() => {
                    const el = document.getElementById(`unit-${incident.id}`) as HTMLSelectElement;
                    const unit = units.find((u) => u.citizenid === el?.value);
                    if (unit) assign(incident, unit);
                  }}>派单</button>
                </div>
              </div>
            {/each}
            <button class="refresh" onclick={refresh} disabled={loading}>刷新</button>
          </section>
        </Pane>

        <Pane id="detail">
          <!-- 只在平板渲染：手机上没有右栏，也不该在 DOM 里多一份按钮 -->
          {#if mode === 'grid' && selectedIncident}
            <section class="card">
              <h3>#{selectedIncident.id} [{selectedIncident.code}] {incidentTitle(selectedIncident)}</h3>
              <p class="muted">P{selectedIncident.priority} · {statusLabel[selectedIncident.status] ?? selectedIncident.status} · {incidentTime(selectedIncident.created_at)}</p>
              {#if selectedIncident.description}<p class="desc">{selectedIncident.description}</p>{/if}
              <div class="actions detail-actions">{@render incidentActions(selectedIncident)}</div>
              <p class="line"><span class="muted">负责人</span> {callsignOf(selectedIncident.primary) ?? '未申领'}</p>
              <p class="line"><span class="muted">单位</span> {selectedIncident.units?.length
                ? selectedIncident.units.map((u) => callsignOf(u.citizenid)).join('、')
                : '无'}</p>
              {#if typeof selectedIncident.x === 'number' && typeof selectedIncident.y === 'number'}
                <p class="line"><span class="muted">坐标</span> {Math.round(selectedIncident.x)}, {Math.round(selectedIncident.y)}</p>
              {/if}
            </section>
          {:else if mode === 'grid'}
            <p class="empty">左边选一张警情</p>
          {/if}
        </Pane>
      </AppSurface>
    </div>

  {:else if page === 'person'}
    <nav class="tabs sub-tabs">
      <button class:active={personSeg === 'citizen'} onclick={() => openPersonSeg('citizen')}>人员</button>
      <button class:active={personSeg === 'vehicle'} onclick={() => openPersonSeg('vehicle')}>车辆</button>
    </nav>

    {#if personSeg === 'citizen'}
      <section class="card">
        <h3>人员查询</h3>
        <div class="lookup">
          <input bind:value={citizenQuery} placeholder="citizenid" />
          <button onclick={() => lookup('citizen')}>查询</button>
        </div>
        {#if lookupError}<p class="err">{lookupError}</p>{/if}
        {#each lookupRows as row}
          {#each personFields(row) as [k, v]}<p class="line"><b>{k}</b> {String(v)}</p>{/each}
          {#if asList(row.warrants).length > 0}
            <p class="line"><b>通缉/令状</b> <span class="tag">{asList(row.warrants).length}</span></p>
            {#each asList(row.warrants) as w}<p class="line">• {describeItem(w)}</p>{/each}
          {/if}
          {#if asList(row.bolo).length > 0}
            <p class="line"><b>BOLO</b> <span class="tag">{asList(row.bolo).length}</span></p>
            {#each asList(row.bolo) as b}<p class="line">• {describeItem(b)}</p>{/each}
          {/if}
          {#if Number(row.active_wanted ?? 0) > 0}
            <p class="line"><b>实时通缉星级</b> <span class="tag">{wantedStars(row.active_wanted)}</span> <span class="muted">{Number(row.active_wanted)} 星</span></p>
          {/if}
        {/each}
      </section>
    {:else}
      <section class="card">
        <h3>车辆查询</h3>
        <div class="lookup">
          <input bind:value={vehicleQuery} placeholder="车牌" />
          <button onclick={() => lookup('vehicle')}>查询</button>
        </div>
        {#if lookupError}<p class="err">{lookupError}</p>{/if}
        {#each lookupRows as row}
          {#each Object.entries(row) as [k, v]}<p class="line"><b>{k}</b> {String(v)}</p>{/each}
        {/each}
      </section>
    {/if}

  {:else if page === 'report'}
    <nav class="tabs sub-tabs">
      <button class:active={reportSeg === 'arrest'} onclick={() => openReportSeg('arrest')}>逮捕</button>
      <button class:active={reportSeg === 'report'} onclick={() => openReportSeg('report')}>报告</button>
      <button class:active={reportSeg === 'citation'} onclick={() => openReportSeg('citation')}>罚单</button>
      <button class:active={reportSeg === 'evidence'} onclick={() => openReportSeg('evidence')}>证据</button>
    </nav>

    {#if reportSeg === 'arrest'}
      <section class="card">
        <h3>一次逮捕提交</h3>
        <div class="form">
          <input bind:value={arrestForm.citizenid} placeholder="目标 citizenid" />
          <button onclick={fillFromInspection}>从最近盘查带入</button>
          <select value={arrestPick} onchange={(e) => { arrestPick = (e.currentTarget as HTMLSelectElement).value; applyIncidentPick(); }}>
            <option value="">从最近警情带入…</option>
            {#each incidents as incident}
              <option value={String(incident.id)}>#{incident.id} [{incident.code}] {incident.title}</option>
            {/each}
          </select>
        </div>
        <div class="form">
          <input bind:value={arrestForm.incident_id} placeholder="关联警情 id（自动带入）" />
          <input bind:value={arrestForm.case_id} placeholder="案件 id（可选）" />
          <input bind:value={arrestForm.location} placeholder="地点（自动/可改）" />
        </div>

        <h3>罪名（可多选）</h3>
        {#if chargesError}<p class="err">{chargesError}</p>{/if}
        {#if chargeRows.length === 0}<p class="empty">暂无可选罪名</p>{/if}
        <div class="charge-list">
          {#each chargeRows as charge (charge.id)}
            <label class="charge">
              <input type="checkbox" checked={selectedChargeIds.includes(String(charge.id))} onchange={() => toggleCharge(charge.id)} />
              <span>{charge.label}</span>
              <span class="muted">{Number(charge.minutes || 0)} 分钟 · ${Number(charge.fine || 0)}</span>
            </label>
          {/each}
        </div>
        <p class="line">合计：<b>{chargeMinutes}</b> 分钟 · <b>${chargeFine}</b> <span class="muted">实际以服务端裁定为准</span></p>

        <div class="form">
          <select class="wide" value="" onchange={(e) => {
            const el = e.currentTarget as HTMLSelectElement;
            applyArrestTemplate(el.value);
            el.value = '';
          }}>
            <option value="">套用逮捕报告模板…</option>
            {#each REPORT_TEMPLATES as t}<option value={t.id}>{t.label}</option>{/each}
          </select>
          <textarea bind:value={arrestForm.details} rows="3" placeholder="报告正文（可选）"></textarea>
        </div>

        <div class="opts">
          <label class="opt">
            <input type="checkbox" bind:checked={arrestOpts.create_citation} />
            <span>同时开罚单</span>
          </label>
          {#if arrestOpts.create_citation}
            <input type="range" min="80" max="120" step="5" bind:value={arrestOpts.citation_pct} disabled={chargeFine === 0} />
            <p class="muted">罚单金额 ${citationAmount}（基准 ${chargeFine}，0.8–1.2×；服务端最终 clamp）</p>
          {/if}
          <label class="opt">
            <input type="checkbox" bind:checked={arrestOpts.create_evidence} />
            <span>登记证据</span>
          </label>
          {#if arrestOpts.create_evidence}
            <input bind:value={arrestOpts.evidence_label} placeholder="证据 label（≥3 字）" />
          {/if}
          <label class="opt">
            <input type="checkbox" bind:checked={arrestOpts.create_case} />
            <span>创建案件</span>
          </label>
          <label class="opt">
            <input type="checkbox" bind:checked={arrestOpts.open_case} />
            <span>同时开庭（创建 justice 案件，Sergeant+）</span>
          </label>
        </div>

        <button class="submit" onclick={submitArrest} disabled={arrestSubmitting}>
          {arrestSubmitting ? '提交中…' : '提交逮捕'}
        </button>
        {#if arrestError}<p class="err">提交失败：{arrestError}</p>{/if}
        {#if arrestResult}
          <p class="notice">报告 #{arrestResult.report_id} · 刑期 {arrestResult.minutes} 分钟 · 罚款 ${arrestResult.fine} · {arrestResult.jailed ? '已入狱' : '未入狱'}{arrestResult.justice_case_id ? ` · 开庭案件 ${arrestResult.justice_case_id}` : ''}</p>
        {/if}

        <h3>最近逮捕</h3>
        {#if arrestRows.length === 0}<p class="empty">暂无</p>{/if}
        {#each arrestRows as row}
          <p class="line">#{String(row.id)} · {String(row.citizenid)} · {formatCharges(row.charges)} <span class="muted">{String(row.officer_citizenid)}</span></p>
        {/each}
      </section>

    {:else if reportSeg === 'report'}
      <section class="card">
        <h3>提交报告</h3>
        <div class="form">
          <select class="wide" value="" onchange={(e) => {
            const el = e.currentTarget as HTMLSelectElement;
            applyReportTemplate(el.value);
            el.value = '';
          }}>
            <option value="">套用报告模板…</option>
            {#each REPORT_TEMPLATES as t}<option value={t.id}>{t.label}</option>{/each}
          </select>
          <input bind:value={reportForm.title} placeholder="标题（必填）" />
          <textarea class="wide" bind:value={reportForm.body} rows="4" placeholder="报告正文（必填，至少 10 字）"></textarea>
        </div>
        <div class="form">
          <select bind:value={reportForm.incident_id} onchange={(e) => applyReportIncident((e.currentTarget as HTMLSelectElement).value)}>
            <option value="">关联警情（可选）</option>
            {#each incidents as incident}
              <option value={String(incident.id)}>#{incident.id} [{incident.code}] {incident.title}</option>
            {/each}
          </select>
          <input bind:value={reportForm.case_id} placeholder="案件 id（可选）" />
          <input bind:value={reportForm.citizenid} placeholder="对象 citizenid（可选）" />
          <input bind:value={reportForm.location} placeholder="地点（可选）" />
        </div>

        <div class="opts">
          <label class="opt">
            <input type="checkbox" bind:checked={reportOpts.evidence} />
            <span>附证据</span>
          </label>
          {#if reportOpts.evidence}
            <div class="form">
              <input bind:value={reportOpts.evidence_label} placeholder="证据名称（≥3 字）" />
              <textarea class="wide" bind:value={reportOpts.evidence_description} rows="2" placeholder="证据描述（可选）"></textarea>
            </div>
          {/if}

          <label class="opt">
            <input type="checkbox" bind:checked={reportOpts.bolo} />
            <span>标记 BOLO</span>
          </label>
          {#if reportOpts.bolo}
            <p class="muted">BOLO 需要 Sergeant+ 权限，服务端最终裁定。</p>
            <div class="opt-row">
              <select bind:value={reportOpts.bolo_kind}>
                <option value="person">人员</option>
                <option value="vehicle">车辆</option>
              </select>
              <input bind:value={reportOpts.bolo_target} placeholder="citizenid / 车牌" />
            </div>
            <div class="opt-row">
              <input bind:value={reportOpts.bolo_reason} placeholder="BOLO 原因（可选）" />
            </div>
          {/if}
        </div>
        <p class="muted">证据 / BOLO 也可在此随报告一并附上，无需切换页面。</p>

        <button class="submit" onclick={createReport} disabled={reportSubmitting}>
          {reportSubmitting ? '提交中…' : '提交报告'}
        </button>
        {#if reportError}<p class="err">提交失败：{reportError}</p>{/if}
        {#if reportResult}
          <p class="notice">
            报告 #{reportResult.report_id}{#if reportResult.evidence_id} · 证据 #{reportResult.evidence_id}{/if}{#if reportResult.bolo} · BOLO 已发布{/if}
          </p>
        {/if}

        <h3>最近报告</h3>
        {#if reportListError}<p class="err">{reportListError}</p>{/if}
        {#if reportRows.length === 0}<p class="empty">暂无报告</p>{/if}
        {#each reportRows as row}
          <p class="line">#{String(row.id)} · {String(row.title)} · {String(row.author_citizenid)}</p>
        {/each}
      </section>

    {:else if reportSeg === 'citation'}
      <section class="card">
        <h3>开罚单</h3>
        <div class="form">
          <select class="wide" value="" onchange={(e) => {
            const el = e.currentTarget as HTMLSelectElement;
            applyCitationTemplate(el.value);
            el.value = '';
          }}>
            <option value="">套用罚单模板…</option>
            {#each CITATION_TEMPLATES as t}<option value={t.id}>{t.label}</option>{/each}
          </select>
          <input bind:value={citationForm.citizenid} placeholder="citizenid" />
          <input bind:value={citationForm.amount} type="number" placeholder="金额" />
          <input bind:value={citationForm.plate} placeholder="车牌(可选)" />
          <input bind:value={citationForm.reason} placeholder="原因（至少 3 字）" />
          <button onclick={issueCitation}>开具</button>
        </div>
        {#if citationError}<p class="err">{citationError}</p>{/if}
        {#each citationRows as row}
          <p class="line">#{String(row.id)} · {String(row.citizenid)} · ${String(row.amount)} · {String(row.reason)} <span class="muted">{String(row.status)}</span></p>
        {/each}
      </section>

    {:else}
      <section class="card">
        <h3>登记证据</h3>
        <div class="form">
          <input bind:value={evidenceForm.label} placeholder="证据名称（≥3 字）" />
          <input bind:value={evidenceForm.incident_id} placeholder="警情 id" />
          <input bind:value={evidenceForm.location} placeholder="发现地点(可选)" />
          <textarea bind:value={evidenceForm.description} rows="2" placeholder="描述"></textarea>
          <button onclick={registerEvidence}>登记</button>
        </div>
        {#each evidenceRows as row}
          <div class="row">
            <div>
              <b>{String(row.exhibit_no ?? '')}</b> {String(row.label)}
              <p class="muted">{String(row.description ?? '')}</p>
            </div>
            <button class="step" onclick={() => showChain(row)}>保管链</button>
          </div>
        {/each}
      </section>
    {/if}

  {:else if page === 'case'}
    <nav class="tabs sub-tabs">
      <button class:active={caseSeg === 'cases'} onclick={() => openCaseSeg('cases')}>案件</button>
      <button class:active={caseSeg === 'bolos'} onclick={() => openCaseSeg('bolos')}>BOLO</button>
      <button class:active={caseSeg === 'warrants'} onclick={() => openCaseSeg('warrants')}>搜查令</button>
    </nav>

    {#if caseSeg === 'cases'}
      <section class="card">
        <h3>新建案件（Sergeant+）</h3>
        <div class="form">
          <input bind:value={caseForm.title} placeholder="案件标题" />
          <input bind:value={caseForm.summary} placeholder="摘要" />
          <button onclick={createCase}>建档</button>
        </div>
        {#each caseRows as row}
          <div class="row">
            <p class="line"><b>{String(row.case_no ?? '')}</b> · {String(row.title)} <span class="muted">{String(row.status)}</span></p>
            <button class="step" onclick={() => openCase(Number(row.id))}>打开</button>
          </div>
        {/each}
        {#if caseDetailError}<p class="err">{caseDetailError}</p>{/if}
        {#if caseDetail}
          <div class="detail">
            <div class="row">
              <h3>{caseDetail.case.case_no} · {caseDetail.case.title}</h3>
              <button class="refresh" onclick={() => (caseDetail = null)}>关闭</button>
            </div>
            <p class="muted">{caseDetail.case.summary}</p>
            <p class="line">报告 {caseDetail.reports.length} · 证据 {caseDetail.evidence.length} · 逮捕 {caseDetail.arrests.length}</p>
            {#each caseDetail.reports as r}
              <div class="line">
                📄 #{String(r.id)} {String(r.title)}
                {#if r.justice_case_id}<span class="tag">justice 案件 {String(r.justice_case_id)}</span>{/if}
                {#if r.justice_status}<span class="tag">{String(r.justice_status)}</span>{/if}
                {#if r.justice_verdict}<p class="muted">判决：{verdictText(r.justice_verdict)}</p>{/if}
              </div>
            {/each}
            {#each caseDetail.evidence as e}
              <p class="line">🧾 {String(e.exhibit_no ?? '')} {String(e.label)}</p>
            {/each}
            {#each caseDetail.arrests as a}
              <div class="line">
                🚔 {String(a.citizenid)} · {formatCharges(a.charges)}
                {#if a.justice_case_id}<span class="tag">justice 案件 {String(a.justice_case_id)}</span>{/if}
                {#if a.justice_status}<span class="tag">{String(a.justice_status)}</span>{/if}
                {#if a.justice_verdict}<p class="muted">判决：{verdictText(a.justice_verdict)}</p>{/if}
              </div>
            {/each}
          </div>
        {/if}
      </section>

    {:else if caseSeg === 'bolos'}
      <section class="card">
        <h3>发布 BOLO（Sergeant+）</h3>
        <div class="form">
          <select bind:value={boloForm.kind}><option value="person">人员</option><option value="vehicle">车辆</option></select>
          <input bind:value={boloForm.target} placeholder="citizenid / 车牌" />
          <input bind:value={boloForm.reason} placeholder="原因" />
          <button onclick={createBolo}>发布</button>
        </div>
        {#each boloRows as row}
          <p class="line">{String(row.kind)} · {String(row.target)} · {String(row.reason)}</p>
        {/each}
      </section>

    {:else}
      <section class="card">
        <h3>申请搜查令（Sergeant+）</h3>
        <div class="form">
          <input bind:value={warrantForm.citizenid} placeholder="citizenid" />
          <input bind:value={warrantForm.reason} placeholder="理由" />
          <button onclick={requestWarrant}>申请</button>
        </div>
        {#each warrantRows as row}
          <div class="row">
            <div>
              <b>{String(row.citizenid)}</b>
              <p class="muted">{String(row.reason)} · {String(row.status)}</p>
            </div>
            {#if row.status === 'requested'}
              <div class="actions">
                <button class="step" onclick={() => decideWarrant(row, true)}>批准</button>
                <button class="clear" onclick={() => decideWarrant(row, false)}>驳回</button>
              </div>
            {/if}
          </div>
        {/each}
      </section>
    {/if}

  {:else if page === 'me'}
    <section class="card">
      <h3>我的状态</h3>
      <div class="status-row">
        <button class:active={myStatus === 'available'} onclick={() => setStatus('available')}>10-8 在勤</button>
        <button class:active={myStatus === 'busy'} onclick={() => setStatus('busy')}>10-6 忙碌</button>
        <button class:active={myStatus === 'off_duty'} onclick={() => setStatus('off_duty')}>10-7 下班</button>
      </div>
      <button class="refresh" onclick={refresh} disabled={loading}>刷新</button>
    </section>
    <section class="card stats">
      <div><b>{units.length}</b><span>单位</span></div>
      <div><b>{openIncidents}</b><span>待处理警情</span></div>
      <div><b>{meInfo?.grade ?? 0}</b><span>职级</span></div>
    </section>
    <section class="card">
      <h3>身份</h3>
      <p class="line"><b>{meInfo?.citizenid ?? $playerData.citizenid}</b> <span class="tag">{meInfo?.callsign || '无呼号'}</span></p>
      <p class="muted">{me?.dept ?? '—'} · {statusLabel[myStatus] ?? myStatus}</p>
      {#if meError}<p class="err">{meError}</p>{/if}
    </section>

    {#if isLieutenant}
      <section class="card">
        <h3>审计（Lieutenant+）</h3>
        {#if auditError}<p class="err">{auditError}</p>{/if}
        {#if auditRows.length === 0}<p class="empty">暂无审计记录</p>{/if}
        {#each auditRows as row}
          <p class="line">{String(row.created_at)} · {String(row.actor_citizenid)} · {String(row.action)} {String(row.target ?? '')}</p>
        {/each}
        <button class="refresh" onclick={loadAudit}>刷新审计</button>
      </section>
    {/if}
  {/if}
</div>

<style>
  .mdt { padding: 14px; height: 100%; overflow-y: auto; color: #e8edf5; font-size: 12px; }
  /* 调度页改成三栏：整页不再滚动，滚动交给每个 pane（否则右栏永远被列表撑长） */
  .mdt-split { display: flex; flex-direction: column; overflow: hidden; }
  .mdt-split .dispatch { flex: 1; min-height: 0; display: flex; flex-direction: column; }
  .mdt-split :global(.pane) { padding: 0 8px; }
  .mdt-split :global(.pane:first-child) { padding-left: 0; }
  .mdt-split :global(.pane:last-child) { padding-right: 0; }
  .mdt-split :global(.pane + .pane) { border-left: 1px solid rgba(255,255,255,.07); }
  .incident.sel { background: rgba(37,99,235,.12); border-radius: 10px; }
  .detail-actions { margin: 8px 0; flex-wrap: wrap; }
  .mdt-head { display: flex; align-items: center; justify-content: space-between; margin-bottom: 10px; }
  .mdt-head h2 { margin: 0; font-size: 16px; }
  .sub, .muted { margin: 2px 0 0; opacity: 0.6; font-size: 11px; }
  .officer-office { color: #93c5fd; }
  .status-pill { font-size: 11px; padding: 4px 8px; border-radius: 999px; background: rgba(255,255,255,.1); }
  .status-pill.on { background: rgba(34,197,94,.25); color: #86efac; }
  .tabs { display: flex; gap: 4px; margin-bottom: 10px; overflow-x: auto; }
  .tabs button { flex: 1; font-size: 11px; padding: 6px 4px; border-radius: 8px; border: 1px solid rgba(255,255,255,.15); background: transparent; color: inherit; }
  .tabs button.active { background: #2563eb; border-color: #2563eb; }
  .tabs.sub-tabs { margin-bottom: 8px; }
  .tabs.sub-tabs button { font-size: 10px; padding: 5px 3px; }
  .tabs.sub-tabs button.active { background: rgba(37,99,235,.55); border-color: rgba(37,99,235,.8); }
  .card { background: rgba(255,255,255,.05); border-radius: 12px; padding: 10px; margin-bottom: 10px; }
  .card h3 { margin: 0 0 8px; font-size: 12px; opacity: 0.8; }
  .drafts .hint { margin: 0 0 8px; font-size: 10.5px; opacity: .6; line-height: 1.5; }
  .lane { display: flex; justify-content: space-between; font-size: 10px; letter-spacing: .6px;
    text-transform: uppercase; opacity: .55; margin: 10px 0 2px; }
  .draft { padding: 8px 0; border-top: 1px solid rgba(255,255,255,.06); }
  .draft:first-of-type { border-top: 0; }
  .dmain { min-width: 0; }
  .dmain b { font-size: 12px; display: block; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .draft .desc { margin: 5px 0 0; font-size: 11px; opacity: .75; line-height: 1.5;
    display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
  .conf { font-size: 10px; padding: 1px 6px; border-radius: 999px; white-space: nowrap; }
  .conf.ok { color: #86efac; background: rgba(22,163,74,.15); border: 1px solid rgba(22,163,74,.4); }
  .conf.warn { color: #fdba74; background: rgba(249,115,22,.15); border: 1px solid rgba(249,115,22,.4); }
  .btns { display: flex; gap: 6px; margin-top: 8px; }
  .btns button { font-family: inherit; font-size: 11px; padding: 6px 12px; border-radius: 8px;
    border: 1px solid rgba(255,255,255,.15); background: transparent; color: inherit; cursor: pointer; }
  .btns button.primary { background: #7c3aed; border-color: #7c3aed; color: #fff; font-weight: 600; }
  .btns button.ghost { color: rgba(255,255,255,.6); }
  .btns button:disabled { opacity: .5; cursor: default; }
  .status-row { display: flex; gap: 6px; flex-wrap: wrap; }
  .status-row button { flex: 1; font-size: 11px; padding: 7px 4px; border-radius: 8px; border: 1px solid rgba(255,255,255,.15); background: transparent; color: inherit; }
  .status-row button.active { background: #16a34a; border-color: #16a34a; }
  .refresh { margin-top: 8px; font-size: 11px; background: transparent; border: 1px solid rgba(255,255,255,.2); color: inherit; border-radius: 8px; padding: 5px 10px; transition: background .15s, transform .1s, border-color .15s; cursor: pointer; }
  .refresh:hover { background: rgba(255,255,255,.12); border-color: rgba(255,255,255,.45); }
  .refresh:active { transform: scale(.94); background: rgba(255,255,255,.2); }
  .refresh:focus-visible { outline: 2px solid #6ea8ff; outline-offset: 2px; }
  .refresh.busy { opacity: .65; cursor: progress; }
  .stats { display: flex; gap: 10px; text-align: center; }
  .stats div { flex: 1; }
  .stats b { display: block; font-size: 22px; }
  .stats span { font-size: 10px; opacity: 0.6; }
  .row { display: flex; align-items: center; justify-content: space-between; gap: 8px; padding: 6px 0; border-bottom: 1px solid rgba(255,255,255,.06); }
  .tag { font-size: 10px; padding: 3px 7px; border-radius: 999px; background: rgba(255,255,255,.1); }
  .tag.npc { margin-left: 6px; background: rgba(168,85,247,.35); color: #e9d5ff; }
  .incident { padding: 8px 0; border-bottom: 1px solid rgba(255,255,255,.08); }
  .desc { font-size: 11px; opacity: 0.75; margin: 4px 0; }
  .assign-row { display: flex; gap: 6px; margin-top: 6px; }
  .assign-row select, .lookup input { flex: 1; background: rgba(0,0,0,.3); border: 1px solid rgba(255,255,255,.15); color: inherit; border-radius: 8px; padding: 6px; font-size: 11px; }
  .assign-row button, .lookup button { font-size: 11px; border: 0; border-radius: 8px; padding: 6px 10px; background: #2563eb; color: #fff; }
  .detail { margin-top: 10px; padding-top: 8px; border-top: 1px solid rgba(255,255,255,.15); }
  .actions { display: flex; gap: 4px; }
  .step { font-size: 10px; border: 0; border-radius: 8px; padding: 5px 8px; background: #f59e0b; color: #111; }
  .clear { font-size: 10px; border: 0; border-radius: 8px; padding: 5px 8px; background: #b91c1c; color: #fff; }
  .actions .ghost { font-size: 10px; border: 1px solid rgba(255,255,255,.22); border-radius: 8px; padding: 4px 8px; background: transparent; color: #9aa6c4; }
  /* 置灰要看得出来是"现在不能点"，而不是加载中 */
  .actions button:disabled { opacity: .4; cursor: not-allowed; }
  .lookup, .form { display: flex; gap: 6px; margin-bottom: 8px; flex-wrap: wrap; }
  .form input, .form textarea, .form select { flex: 1 1 45%; background: rgba(0,0,0,.3); border: 1px solid rgba(255,255,255,.15); color: inherit; border-radius: 8px; padding: 6px; font-size: 11px; }
  .form textarea.wide, .form select.wide { flex-basis: 100%; }
  .form button { border: 0; border-radius: 8px; padding: 6px 10px; background: #2563eb; color: #fff; font-size: 11px; }
  .charge-list { max-height: 200px; overflow-y: auto; margin-bottom: 6px; }
  .charge { display: flex; align-items: center; gap: 6px; padding: 5px 0; border-bottom: 1px solid rgba(255,255,255,.06); }
  .charge .muted { margin-left: auto; white-space: nowrap; }
  .opts { display: flex; flex-direction: column; gap: 6px; margin: 8px 0; }
  .opt { display: flex; align-items: center; gap: 6px; }
  .opts input:not([type="checkbox"]):not([type="range"]) { background: rgba(0,0,0,.3); border: 1px solid rgba(255,255,255,.15); color: inherit; border-radius: 8px; padding: 6px; font-size: 11px; }
  .opts input[type="range"] { width: 100%; padding: 0; border: 0; background: transparent; accent-color: #2563eb; }
  .opt-row { display: flex; gap: 6px; }
  .opt-row select { background: rgba(0,0,0,.3); border: 1px solid rgba(255,255,255,.15); color: inherit; border-radius: 8px; padding: 6px; font-size: 11px; }
  .opt-row input { flex: 1; }
  .submit { width: 100%; font-size: 12px; border: 0; border-radius: 8px; padding: 8px 12px; background: #16a34a; color: #fff; }
  .submit:disabled { opacity: .5; }
  .line { margin: 3px 0; }
  .empty { opacity: 0.6; }
  .err { color: #fca5a5; font-size: 11px; }
  .notice { color: #86efac; font-size: 11px; }
</style>
