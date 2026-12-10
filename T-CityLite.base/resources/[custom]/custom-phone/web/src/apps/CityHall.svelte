<script lang="ts">
  // 市政厅 App —— 只读身份卡 + 执照/许可 + 签发记录。
  //
  // 数据全部来自服务端快照（CityHall.svelte 不读 playerData、不自己拼身份字段）：
  //   queryApp('cityhall', 'snapshot') → { profile, quals, records, error }
  // 权限与可见性仍由服务端 registry 决定；这里没有写路径，也没有申领/支付按钮。
  import { onMount } from 'svelte';
  import { queryApp } from '../stores/apps';

  type CityHallProfile = {
    name?: string;
    citizenid?: string;
    birthdate?: string;
    phone?: string;
    job_label?: string;
    job_name?: string;
    org_id?: string;
    org_label?: string;
    rank?: string;
    class?: string;
    public_office?: boolean;
  };

  type Qualification = {
    qual_id: string;
    label?: string;
    kind?: string;
    status?: string;
    issuer?: string;
    issued_at?: string | null;
    expires_at?: string | null;
    grandfathered?: boolean;
    ref_tail?: string | null;
  };

  type Snapshot = {
    profile?: CityHallProfile;
    quals?: Qualification[];
    records?: Qualification[];
    generated_at?: number;
    error?: string | null;
  };

  type Tab = 'card' | 'quals' | 'records';

  // CH-B 档案优先：目录 01/02/03。
  const TABS: Array<[Tab, string, string]> = [
    ['card', '身份卡', '01'],
    ['quals', '执照与许可', '02'],
    ['records', '签发记录', '03'],
  ];

  const CLASS_LABELS: Record<string, string> = {
    civilian: '平民',
    public_office: '公职',
  };

  // 状态一律用公务中文；原始状态码只作为映射键，不直出到界面。
  const STATUS_LABELS: Record<string, string> = {
    active: '有效',
    suspended: '暂停使用',
    revoked: '已吊销',
    expired: '已过期',
  };

  let snapshot = $state<Snapshot | null>(null);
  let loading = $state(false);
  // 只保留原始错误码用于判断错误态；界面只出中文兜底，不出错误码。
  let error = $state('');
  let tab = $state<Tab>('card');

  const profile = $derived(snapshot?.profile ?? null);
  const quals = $derived(snapshot?.quals ?? []);
  const records = $derived(snapshot?.records ?? []);
  const displayName = $derived(profile?.name?.trim() || '未知市民');
  const initial = $derived(displayName.slice(0, 1).toUpperCase() || '?');
  const classLabel = $derived(CLASS_LABELS[profile?.class ?? ''] ?? profile?.class ?? '平民');

  function statusText(status: string | null | undefined): string {
    return STATUS_LABELS[status ?? ''] ?? '状态待核';
  }

  function statusClass(status: string | null | undefined): string {
    if (status === 'active' || status === 'suspended' || status === 'revoked' || status === 'expired') {
      return status;
    }
    return 'unknown';
  }

  // 状态必须带下一步：每条执照都给出「去哪、带什么」。
  function statusDesc(qual: Qualification): string {
    switch (qual.status) {
      case 'active':
        return '可用于日常驾驶与常规核验。';
      case 'suspended':
        return '由签发机关作出，请联系作出机关复核。';
      case 'revoked':
        return '不可恢复，如需重新取得须全套重新申领。';
      case 'expired': {
        const date = dateText(qual.expires_at);
        return date === '—' ? '须前往市政厅续期。' : `原到期日 ${date}，须前往市政厅续期。`;
      }
      default:
        return '请前往市政厅 1 号窗口核对。';
    }
  }

  function dateText(value: string | null | undefined): string {
    if (!value || value === '0000-00-00 00:00:00') return '—';
    return value;
  }

  function expiryText(value: string | null | undefined): string {
    if (!value || value === '0000-00-00 00:00:00') return '长期有效';
    return `至 ${dateText(value)}`;
  }

  async function load() {
    loading = true;
    error = '';
    const res = await queryApp('cityhall', 'snapshot');
    const data = res.data as Snapshot | undefined;
    if (res.success && data) {
      snapshot = data;
      // 快照可以同时有数据与错误（例如身份服务不可用但职业档案仍可用）。
      if (data.error) error = data.error;
    } else {
      snapshot = null;
      error = res.error || 'load_failed';
    }
    loading = false;
  }

  onMount(load);
</script>

<div class="cityhall-app app-transition">
  <header class="cityhall-head">
    <div class="wordmark">
      <span class="wordmark-top">CITY OF LOS SANTOS</span>
      <span class="wordmark-sub">DEPARTMENT OF RECORDS · 市政厅</span>
      <span class="dossier-line">市民档案卷宗</span>
    </div>
    <div class="seal" aria-hidden="true">LS</div>
  </header>

  <p class="access-note">仅本人可查阅 · 需本人在场并出示身份证明。</p>

  <div class="toolbar">
    <nav class="tabs" aria-label="市政厅档案目录">
      {#each TABS as [key, label, index] (key)}
        <button class:active={tab === key} onclick={() => (tab = key)}>
          <span class="tab-no">{index}</span>{label}
        </button>
      {/each}
    </nav>
    <button class="refresh-btn" onclick={load} disabled={loading}>
      {loading ? '刷新中…' : '刷新'}
    </button>
  </div>

  {#if error}
    <p class="error-bar" role="alert">档案暂时无法调取 · 民政系统未响应，请稍后在市政厅终端重试。</p>
  {/if}

  {#if loading && !snapshot}
    <div class="skeleton" aria-hidden="true">
      <div class="skeleton-line wide"></div>
      <div class="skeleton-line"></div>
      <div class="skeleton-line short"></div>
    </div>
    <p class="empty">正在调取市政档案…</p>
  {:else if !snapshot}
    <!-- 查询失败（no_response / timeout / app_forbidden）只由上面的 error-bar 表达：
         此时给「去 1 号窗口」等于把服务宕机说成未登记，玩家会白跑一趟。 -->
    {#if !error}
      <p class="empty">暂未查到本人身份登记，请前往市政厅 1 号窗口核对。</p>
    {/if}
  {:else if tab === 'card'}
    <section class="id-card" aria-label="洛圣都市民身份卡">
      <div class="id-head">
        <div class="avatar" aria-hidden="true">{initial}</div>
        <div class="id-title">
          <p class="id-overline">LOS SANTOS RESIDENT</p>
          <h2 class="id-name">{displayName}</h2>
          <p class="id-cid">CID {profile?.citizenid ?? '—'}</p>
        </div>
        <div class="seal small" aria-hidden="true">LS</div>
      </div>

      <div class="id-grid">
        <div class="id-field"><span>出生日期</span><b>{profile?.birthdate ?? '—'}</b></div>
        <div class="id-field"><span>电话</span><b>{profile?.phone ?? '—'}</b></div>
        <div class="id-field">
          <span>职业</span>
          <b>{profile?.job_label ?? '—'}{#if profile?.rank} · {profile.rank}{/if}</b>
        </div>
        <div class="id-field"><span>组织</span><b>{profile?.org_label ?? '—'}</b></div>
        <div class="id-field"><span>身份类别</span><b>{classLabel}</b></div>
        <div class="id-field"><span>公职身份</span><b>{profile?.public_office ? '是' : '否'}</b></div>
      </div>

      <p class="id-foot">本卡由洛圣都民政局签发 · 编号 {profile?.citizenid ?? '—'}</p>
    </section>
  {:else if tab === 'quals'}
    {#if quals.length === 0}
      <p class="empty">尚无执照记录。请携带身份证明与公民编号前往市政厅一楼 3 号窗口申领。</p>
    {:else}
      <p class="list-note">证照清单 · 共 {quals.length} 张 · 文号仅显示后 6 位</p>
      <ul class="qual-list" aria-label="证照清单">
        {#each quals as qual (qual.qual_id)}
          <li class="qual-row">
            <div class="qual-head">
              <div class="qual-title">
                <span class="qual-label">{qual.label ?? qual.qual_id}</span>
                <span class="qual-id">{qual.qual_id}</span>
              </div>
              <span class="status-chip {statusClass(qual.status)}">{statusText(qual.status)}</span>
            </div>
            <p class="status-desc">{statusDesc(qual)}</p>
            <div class="qual-fields">
              <div class="qual-field">
                <span>签发机关</span>
                <b>{qual.issuer || '—'}</b>
              </div>
              <div class="qual-field">
                <span>到期日</span>
                <b>{expiryText(qual.expires_at)}</b>
              </div>
              <div class="qual-field">
                <span>文号</span>
                <b>···{qual.ref_tail || '—'}</b>
              </div>
            </div>
            {#if qual.grandfathered}
              <span class="inherit-tag">继承资质</span>
            {/if}
          </li>
        {/each}
      </ul>
    {/if}
  {:else}
    {#if records.length === 0}
      <p class="empty">尚无执照记录。请携带身份证明与公民编号前往市政厅一楼 3 号窗口申领。</p>
    {:else}
      <p class="list-note">签发记录 · 文号仅显示后 6 位</p>
      <ul class="record-list">
        {#each records as record, index (record.qual_id + ':' + index)}
          <li class="record-row">
            <span class="record-kind">+ 新发</span>
            <div class="record-main">
              <span class="record-label">{record.label ?? record.qual_id}</span>
              <span class="record-meta">{dateText(record.issued_at)} · {record.issuer || '—'}</span>
              <span class="record-ref">文号 ···{record.ref_tail || '—'}</span>
            </div>
            <span class="status-chip {statusClass(record.status)}">{statusText(record.status)}</span>
          </li>
        {/each}
      </ul>
    {/if}
  {/if}
</div>

<style>
  .cityhall-app {
    height: 100%;
    box-sizing: border-box;
    overflow-y: auto;
    padding: 14px 14px 22px;
    color: #e8edf5;
    background:
      radial-gradient(circle at 88% -12%, rgba(216, 181, 107, 0.16), transparent 52%),
      linear-gradient(180deg, #121a27 0%, #0d131d 100%);
  }

  .cityhall-head {
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 4px 2px 12px;
    border-bottom: 1px solid rgba(216, 181, 107, 0.26);
  }

  .wordmark {
    display: flex;
    flex-direction: column;
    gap: 3px;
    min-width: 0;
  }

  .wordmark-top {
    font-size: 16px;
    font-weight: 800;
    letter-spacing: 1.1px;
    color: #f1dda8;
  }

  .wordmark-sub {
    font-size: 10px;
    letter-spacing: 0.7px;
    color: rgba(232, 237, 245, 0.62);
  }

  .dossier-line {
    font-size: 9px;
    letter-spacing: 0.6px;
    color: rgba(216, 181, 107, 0.78);
  }

  .seal {
    margin-left: auto;
    width: 46px;
    height: 46px;
    flex: none;
    display: grid;
    place-items: center;
    border-radius: 50%;
    border: 2px solid #d8b56b;
    box-shadow: inset 0 0 0 3px rgba(216, 181, 107, 0.16);
    background: radial-gradient(circle at 35% 28%, rgba(216, 181, 107, 0.24), rgba(216, 181, 107, 0.05));
    color: #f1dda8;
    font-family: Georgia, 'Times New Roman', serif;
    font-weight: 700;
    font-size: 15px;
    letter-spacing: 0.6px;
  }

  .seal.small {
    width: 38px;
    height: 38px;
    margin-left: 0;
    font-size: 12px;
  }

  .access-note {
    margin: 9px 0 0;
    padding: 7px 10px;
    border-radius: 8px;
    border: 1px solid rgba(216, 181, 107, 0.22);
    background: rgba(216, 181, 107, 0.07);
    font-size: 10px;
    line-height: 1.4;
    color: #e8cf92;
  }

  .toolbar {
    display: flex;
    align-items: center;
    gap: 8px;
    margin: 10px 0;
  }

  .tabs {
    display: flex;
    flex: 1;
    min-width: 0;
    gap: 4px;
    padding: 3px;
    border-radius: 10px;
    background: rgba(255, 255, 255, 0.05);
    border: 1px solid rgba(255, 255, 255, 0.07);
  }

  .tabs button {
    flex: 1;
    min-width: 0;
    border: 0;
    border-radius: 8px;
    padding: 7px 2px;
    background: transparent;
    color: rgba(232, 237, 245, 0.66);
    font-size: 11.5px;
    cursor: pointer;
  }

  .tab-no {
    margin-right: 4px;
    font-family: ui-monospace, 'Cascadia Mono', Consolas, monospace;
    font-size: 9px;
    opacity: 0.72;
  }

  .tabs button.active {
    background: rgba(216, 181, 107, 0.18);
    color: #f1dda8;
    font-weight: 700;
  }

  .refresh-btn {
    flex: none;
    border: 1px solid rgba(255, 255, 255, 0.18);
    border-radius: 8px;
    padding: 7px 10px;
    background: rgba(255, 255, 255, 0.07);
    color: inherit;
    font-size: 11px;
    cursor: pointer;
  }

  .refresh-btn:disabled {
    opacity: 0.55;
    cursor: default;
  }

  .error-bar {
    margin: 0 0 10px;
    padding: 8px 10px;
    border-radius: 9px;
    border: 1px solid rgba(239, 68, 68, 0.35);
    background: rgba(239, 68, 68, 0.13);
    color: #fca5a5;
    font-size: 11.5px;
    line-height: 1.4;
  }

  .id-card {
    position: relative;
    padding: 14px;
    border-radius: 14px;
    border: 1px solid rgba(216, 181, 107, 0.38);
    background:
      linear-gradient(135deg, rgba(216, 181, 107, 0.12), transparent 45%),
      linear-gradient(180deg, #1a2331 0%, #141b26 100%);
    box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.06);
  }

  .id-head {
    display: flex;
    align-items: center;
    gap: 12px;
    padding-bottom: 12px;
    border-bottom: 1px dashed rgba(216, 181, 107, 0.3);
  }

  .avatar {
    width: 54px;
    height: 54px;
    flex: none;
    display: grid;
    place-items: center;
    border-radius: 50%;
    background: linear-gradient(145deg, #2b3a52, #1a2433);
    border: 1px solid rgba(216, 181, 107, 0.42);
    color: #f1dda8;
    font-size: 24px;
    font-weight: 800;
  }

  .id-title {
    min-width: 0;
    flex: 1;
  }

  .id-overline {
    margin: 0;
    font-size: 8.5px;
    letter-spacing: 1.3px;
    color: rgba(216, 181, 107, 0.8);
  }

  .id-name {
    margin: 3px 0 2px;
    font-size: 17px;
    line-height: 1.2;
    word-break: break-word;
  }

  .id-cid {
    margin: 0;
    font-family: ui-monospace, 'Cascadia Mono', Consolas, monospace;
    font-size: 11px;
    color: rgba(232, 237, 245, 0.7);
  }

  .id-grid {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 10px 12px;
    padding: 12px 0 4px;
  }

  .id-field {
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
  }

  .id-field span {
    font-size: 9.5px;
    letter-spacing: 0.5px;
    color: rgba(232, 237, 245, 0.52);
  }

  .id-field b {
    font-size: 12px;
    font-weight: 600;
    word-break: break-word;
  }

  .id-foot {
    margin: 10px 0 0;
    padding-top: 9px;
    border-top: 1px solid rgba(255, 255, 255, 0.07);
    font-size: 9.5px;
    letter-spacing: 0.4px;
    color: rgba(232, 237, 245, 0.45);
    text-align: center;
  }

  .list-note {
    margin: 0 0 8px;
    font-size: 9.5px;
    letter-spacing: 0.3px;
    color: rgba(232, 237, 245, 0.5);
  }

  .qual-list,
  .record-list {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }

  .qual-row {
    padding: 11px 12px;
    border-radius: 12px;
    background: rgba(255, 255, 255, 0.06);
    border: 1px solid rgba(255, 255, 255, 0.07);
  }

  .qual-head {
    display: flex;
    align-items: flex-start;
    gap: 8px;
  }

  .qual-title {
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
    flex: 1;
  }

  .qual-label {
    font-size: 13px;
    font-weight: 700;
    min-width: 0;
  }

  .qual-id {
    font-family: ui-monospace, 'Cascadia Mono', Consolas, monospace;
    font-size: 10px;
    color: rgba(232, 237, 245, 0.52);
  }

  .status-desc {
    margin: 6px 0 0;
    font-size: 10.5px;
    line-height: 1.45;
    color: rgba(232, 237, 245, 0.6);
  }

  .qual-fields {
    display: grid;
    grid-template-columns: 1fr 1.2fr 0.8fr;
    gap: 6px 8px;
    margin-top: 9px;
    padding-top: 8px;
    border-top: 1px dashed rgba(255, 255, 255, 0.08);
  }

  .qual-field {
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
  }

  .qual-field span {
    font-size: 9px;
    letter-spacing: 0.4px;
    color: rgba(232, 237, 245, 0.45);
  }

  .qual-field b {
    font-size: 10px;
    font-weight: 600;
    word-break: break-word;
    color: rgba(232, 237, 245, 0.86);
  }

  .status-chip {
    flex: none;
    margin-left: auto;
    padding: 2px 8px;
    border-radius: 999px;
    font-family: ui-monospace, 'Cascadia Mono', Consolas, monospace;
    font-size: 9.5px;
    font-weight: 700;
    letter-spacing: 0.3px;
  }

  .status-chip.active {
    color: #86efac;
    background: rgba(34, 197, 94, 0.16);
    border: 1px solid rgba(34, 197, 94, 0.32);
  }

  .status-chip.suspended {
    color: #fcd34d;
    background: rgba(245, 158, 11, 0.16);
    border: 1px solid rgba(245, 158, 11, 0.32);
  }

  .status-chip.revoked {
    color: #fca5a5;
    background: rgba(239, 68, 68, 0.16);
    border: 1px solid rgba(239, 68, 68, 0.32);
  }

  .status-chip.expired,
  .status-chip.unknown {
    color: #cbd5e1;
    background: rgba(148, 163, 184, 0.16);
    border: 1px solid rgba(148, 163, 184, 0.3);
  }

  .inherit-tag {
    display: inline-block;
    margin-top: 8px;
    padding: 2px 7px;
    border-radius: 6px;
    background: rgba(216, 181, 107, 0.14);
    border: 1px solid rgba(216, 181, 107, 0.28);
    color: #e8cf92;
    font-size: 9.5px;
    font-weight: 600;
  }

  .record-row {
    display: flex;
    align-items: center;
    gap: 9px;
    padding: 9px 10px;
    border-radius: 11px;
    background: rgba(255, 255, 255, 0.055);
    border: 1px solid rgba(255, 255, 255, 0.06);
  }

  .record-kind {
    flex: none;
    font-size: 9.5px;
    font-weight: 700;
    color: #86efac;
  }

  .record-main {
    min-width: 0;
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 1px;
  }

  .record-label {
    font-size: 12px;
    font-weight: 600;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .record-meta {
    font-size: 9.5px;
    color: rgba(232, 237, 245, 0.52);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .record-ref {
    font-family: ui-monospace, 'Cascadia Mono', Consolas, monospace;
    font-size: 9.5px;
    color: rgba(232, 237, 245, 0.55);
  }

  .record-row .status-chip {
    margin-left: 0;
  }

  .empty {
    margin: 10px 0;
    padding: 22px 12px;
    text-align: center;
    border-radius: 12px;
    border: 1px dashed rgba(255, 255, 255, 0.13);
    font-size: 12px;
    line-height: 1.6;
    color: rgba(232, 237, 245, 0.55);
  }

  .skeleton {
    display: flex;
    flex-direction: column;
    gap: 9px;
    padding: 14px;
    border-radius: 14px;
    background: rgba(255, 255, 255, 0.04);
    border: 1px solid rgba(255, 255, 255, 0.06);
  }

  .skeleton-line {
    height: 11px;
    width: 70%;
    border-radius: 6px;
    background: linear-gradient(90deg, rgba(255, 255, 255, 0.06), rgba(255, 255, 255, 0.14), rgba(255, 255, 255, 0.06));
    background-size: 220% 100%;
    animation: cityhall-shimmer 1.4s linear infinite;
  }

  .skeleton-line.wide { width: 92%; height: 15px; }
  .skeleton-line.short { width: 45%; }

  @keyframes cityhall-shimmer {
    from { background-position: 130% 0; }
    to { background-position: -60% 0; }
  }
</style>
