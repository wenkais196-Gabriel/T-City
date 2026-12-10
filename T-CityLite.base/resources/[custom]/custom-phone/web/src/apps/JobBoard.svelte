<script lang="ts">
  import { activeApp, jobBoardTasks, playerData } from '../stores/phone';
  import { fetchNui } from '../utils/nui';

  // S8b：core-identity 投影的 office 快照（只读；缺省 = 老角色，走 legacy）。
  type OfficeProjection = {
    office_id?: number | string;
    branch?: string;
    agency?: string;
    rank?: number;
    rank_name?: string;
    jurisdiction?: string;
    status?: string;
  };
  type QualProjection = { status?: string; kind?: string };

  type ProfessionalProfile = {
    job?: string;
    job_label?: string;
    grade?: string;
    org?: string;
    org_label?: string;
    rep?: number;
    rep_gain?: number;
    rep_effective?: number;
    rank?: string;
    next_threshold?: number | null;
    professional?: boolean;
  };

  // S6d：货运身份档案（服务端 GetTruckerTier 的只读投影）。
  type TruckerContract = {
    id?: string;
    title?: string;
    tier_label?: string;
    required_rep?: number;
    unlocked?: boolean;
    remaining?: number;
  };
  type TruckerTier = {
    rank?: string;
    rank_label?: string;
    rep?: number;
    next_rank_label?: string;
    next_threshold?: number | null;
    remaining?: number;
    contracts?: TruckerContract[];
  };

  const RANK_LABELS: Record<string, string> = {
    apprentice: '学徒',
    journeyman: '熟练',
    expert: '专家',
    master: '大师',
  };

  const NEXT_RANK_LABELS: Record<string, string> = {
    apprentice: '熟练',
    journeyman: '专家',
    expert: '大师',
  };

  const profile = $derived($playerData?.career?.professional_profile as ProfessionalProfile | undefined);
  const careerJob = $derived(
    profile?.job_label ||
      $playerData?.career?.job_label ||
      $playerData?.career?.job_name ||
      $playerData?.career?.primary_role ||
      '无业',
  );
  const careerRankKey = $derived(profile?.rank || 'apprentice');
  const careerRankLabel = $derived(RANK_LABELS[careerRankKey] ?? careerRankKey);
  const careerRepRaw = $derived(Number(profile?.rep_effective ?? profile?.rep ?? 0));
  const careerRep = $derived(Number.isFinite(careerRepRaw) ? Math.round(careerRepRaw * 10) / 10 : 0);
  const careerNextThreshold = $derived.by(() => {
    if (profile && profile.next_threshold === null) return null;
    const raw = profile?.next_threshold;
    if (raw !== undefined && Number.isFinite(Number(raw))) return Number(raw);
    return careerRankKey === 'master' ? null : 250;
  });
  const careerNextRankLabel = $derived(NEXT_RANK_LABELS[careerRankKey] ?? '');
  const careerRemaining = $derived(
    careerNextThreshold !== null ? Math.max(0, Math.ceil(careerNextThreshold - careerRepRaw)) : 0,
  );
  const isProfessional = $derived(profile?.professional === true);
  // S8b：显示层只读 metadata.identity 投影。office 有值就优先于 legacy job；
  // class 缺省 civilian，有 office 时按 public_office 展示。
  const identityOffice = $derived(
    ($playerData?.career?.office as OfficeProjection | undefined) ?? null,
  );
  const identityClass = $derived(
    $playerData?.career?.class === 'public_office' || identityOffice
      ? 'public_office'
      : 'civilian',
  );
  const officeLabel = $derived(
    identityOffice
      ? [identityOffice.agency, identityOffice.rank_name].filter(Boolean).join(' · ')
      : '',
  );
  const identityJobLabel = $derived(officeLabel || careerJob);
  const identityQuals = $derived(
    ($playerData?.career?.quals as Record<string, QualProjection> | undefined) ?? {},
  );
  const qualTotal = $derived(Object.keys(identityQuals).length);
  const activeQualCount = $derived(
    Object.values(identityQuals).filter((entry) => entry?.status === 'active').length,
  );
  // 与服务端 jobboard.lua 同形：有 office 就只认 active administration/city；
  // 完全没 office 投影时才回退 legacy mayor。NUI 隐藏不是授权，服务端仍会判。
  const canPublishCityProject = $derived.by(() => {
    if (identityOffice) {
      return identityOffice.status === 'active'
        && identityOffice.branch === 'administration'
        && identityOffice.agency === 'city';
    }
    return $playerData?.career?.primary_role === 'mayor';
  });
  // S6d：可接合同 = 档位已解锁的分档合同名（冷链/危险品/黑市）+ 下一档差额 rep。
  const trucker = $derived($playerData?.career?.trucker_tier as TruckerTier | undefined);
  const unlockedContractNames = $derived(
    (trucker?.contracts ?? [])
      .filter((contract) => contract.unlocked === true)
      .map((contract) => contract.title ?? contract.id ?? '')
      .filter((name) => name !== ''),
  );
  const truckerNextDeficit = $derived.by(() => {
    if (!trucker || trucker.next_threshold === null || trucker.next_threshold === undefined) return null;
    const remaining = Number(trucker.remaining);
    if (Number.isFinite(remaining)) return Math.max(0, Math.ceil(remaining));
    return Math.max(0, Math.ceil(Number(trucker.next_threshold) - Number(trucker.rep ?? 0)));
  });
  const truckerContracts = $derived(trucker?.contracts ?? []);

  let successMsg = $state('');
  let errorMsg = $state('');
  let acceptingId = $state<number | null>(null);

  const clearMessages = () => {
    successMsg = '';
    errorMsg = '';
  };

  const handleAcceptJob = async (id: number) => {
    clearMessages();
    acceptingId = id;

    try {
      const res = await fetchNui('acceptJobBoardTask', { id });
      if (res.success) {
        // Sync status locally
        jobBoardTasks.update(list => list.map(j => {
          if (j.id === id) {
            return { ...j, status: 'taken', taken_by: $playerData.citizenid };
          }
          return j;
        }));
        successMsg = res.message || 'Job accepted! GPS routing activated.';
      } else {
        errorMsg = res.message || 'Failed to accept job';
      }
    } catch (err) {
      errorMsg = 'Failed to accept job. Network error.';
    } finally {
      acceptingId = null;
    }
  };

  const formatMoney = (val: number) => {
    return new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD', maximumFractionDigits: 0 }).format(val);
  };
</script>

<div class="jobboard-app app-transition">
  <!-- App Header -->
  <div class="app-header">
    <span class="app-title">📋 Job Board</span>
  </div>

  <div class="app-content phone-scrollable">
    {#if successMsg}
      <div class="success-banner">{successMsg}</div>
    {/if}
    {#if errorMsg}
      <div class="err-banner">{errorMsg}</div>
    {/if}

    <section class="career-profile-card" aria-label="职业档案">
      <div class="profile-row">
        <span class="profile-title">职业档案</span>
        <span class="profile-rank">
          {careerRankLabel}
          {#if isProfessional}
            <span class="pro-badge">专业认证</span>
          {/if}
        </span>
      </div>
      <div class="profile-meta">
        <span
          class="profile-job"
          data-identity-class={identityClass}
          data-office-agency={identityOffice?.agency ?? ''}
          data-office-rank={identityOffice?.rank_name ?? ''}
        >{identityJobLabel}</span>
        <span class="profile-rep">声望 {careerRep}</span>
      </div>
      <div class="profile-identity">
        <span class="profile-class" data-class={identityClass}>
          {identityClass === 'public_office' ? '公职' : '市民'}
        </span>
        {#if identityOffice && identityOffice.status && identityOffice.status !== 'active'}
          <span class="office-status" data-office-status={identityOffice.status}>{identityOffice.status}</span>
        {/if}
        {#if qualTotal > 0}
          <span class="profile-quals">资质 {activeQualCount}/{qualTotal} 生效</span>
        {/if}
      </div>
      <div class="profile-next">
        {#if careerNextThreshold !== null}
          距下一档（{careerNextRankLabel} {careerNextThreshold}）还差 {careerRemaining}
        {:else}
          已达最高档位（大师）
        {/if}
      </div>
      <!-- S6d：货运身份「可接合同」——已解锁的合同名 + 下一档差额 rep。 -->
      {#if trucker}
        <div class="profile-contracts">
          <span class="contracts-label">可接合同：</span>
          {#if unlockedContractNames.length > 0}
            <span class="contracts-names">{unlockedContractNames.join('、')}</span>
          {:else}
            <span class="contracts-names muted">暂无（先攒货运声望）</span>
          {/if}
          {#if truckerNextDeficit !== null}
            <span class="contracts-next">
              距下一档（{trucker.next_rank_label} {trucker.next_threshold}）还差 {truckerNextDeficit} rep
            </span>
          {:else}
            <span class="contracts-next">已达最高档位（资深）</span>
          {/if}
        </div>
      {/if}
    </section>

    {#if canPublishCityProject}
      <!-- S8b：发布入口只做展示；真正授权在服务端 jobboard.lua。 -->
      <section class="publish-entry glass-card" aria-label="城市工程发布入口">
        <div class="publish-copy">
          <span class="publish-title">城市工程发布</span>
          <span class="publish-hint">
            以市长身份发布公共工程{#if officeLabel} · {officeLabel}{/if}
          </span>
        </div>
        <button class="phone-btn publish-btn" onclick={() => activeApp.set('leader_mayor')}>
          前往发布
        </button>
      </section>
    {/if}

    {#if truckerContracts.length > 0}
      <!-- S6d：分档货运合同。未达档位的灰显 + 写明差额 rep —— 不隐藏。 -->
      <section class="contracts-card" aria-label="货运合同">
        <div class="profile-row">
          <span class="profile-title">货运合同</span>
          <span class="profile-rank">{trucker?.rank_label ?? ''}</span>
        </div>
        <ul class="contract-list">
          {#each truckerContracts as contract (contract.id)}
            <li class="contract-row" class:locked={contract.unlocked !== true}>
              <span class="contract-name">{contract.title ?? contract.id}</span>
              <span class="contract-req">{contract.tier_label} · rep {contract.required_rep}</span>
              {#if contract.unlocked === true}
                <span class="contract-state unlocked">已解锁</span>
              {:else}
                <span class="contract-state locked">还差 {contract.remaining} rep</span>
              {/if}
            </li>
          {/each}
        </ul>
      </section>
    {/if}

    <div class="info-tag glass-card">
      💡 Accept public works to earn pocket rewards. Drive safe!
    </div>

    <!-- Task List -->
    {#if $jobBoardTasks.length === 0}
      <div class="empty-state">No active projects available</div>
    {:else}
      <div class="tasks-list">
        {#each $jobBoardTasks as job (job.id)}
          <div class="task-card glass-card {job.status}">
            <div class="task-header">
              <span class="task-tag">{job.status.toUpperCase()}</span>
              <span class="task-reward">{formatMoney(job.reward)}</span>
            </div>
            <span class="task-title">{job.title}</span>
            <p class="task-desc">{job.description}</p>
            
            <div class="task-actions">
              {#if job.status === 'open'}
                <button 
                  class="phone-btn accept-btn" 
                  disabled={acceptingId !== null} 
                  onclick={() => handleAcceptJob(job.id)}
                >
                  {acceptingId === job.id ? 'Accepting...' : 'Accept Project'}
                </button>
              {:else if job.status === 'taken'}
                {#if job.taken_by === $playerData.citizenid}
                  <div class="status-indicator taken-by-me">GPS Active • En Route</div>
                {:else}
                  <div class="status-indicator taken-by-other">Taken by another citizen</div>
                {/if}
              {:else if job.status === 'completed'}
                <div class="status-indicator completed">Project Completed ✓</div>
              {/if}
            </div>
          </div>
        {/each}
      </div>
    {/if}
  </div>
</div>

<style>
  .jobboard-app {
    display: flex;
    flex-direction: column;
    height: 100%;
    background: #09090b;
  }

  .app-header {
    height: 55px;
    display: flex;
    align-items: center;
    padding: 0 18px;
    border-bottom: 1px solid #1f1f23;
  }

  .app-title {
    font-size: 18px;
    font-weight: 700;
  }

  .app-content {
    flex: 1;
    overflow-y: auto;
    padding: 12px 16px;
    padding-bottom: 24px;
    display: flex;
    flex-direction: column;
    gap: 12px;
  }

  .info-tag {
    padding: 10px 14px;
    font-size: 11.5px;
    color: #bbb;
    line-height: 1.4;
    border-left: 3.5px solid hsl(var(--phone-accent));
    background: rgba(138, 43, 226, 0.04);
  }

  .career-profile-card {
    padding: 10px 12px;
    border-radius: 10px;
    background: rgba(255, 255, 255, 0.04);
    border: 1px solid rgba(255, 255, 255, 0.08);
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .profile-row,
  .profile-meta {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }

  .profile-title {
    font-size: 11px;
    color: #a1a1aa;
  }

  .profile-rank {
    font-size: 11.5px;
    font-weight: 700;
    color: #93c5fd;
    display: inline-flex;
    align-items: center;
    gap: 6px;
  }

  .pro-badge {
    font-size: 10px;
    padding: 1px 6px;
    border-radius: 999px;
    background: rgba(34, 197, 94, 0.16);
    color: #86efac;
    font-weight: 600;
  }

  .profile-job {
    font-size: 13px;
    font-weight: 700;
    color: #f4f4f5;
  }

  .profile-rep {
    font-size: 12px;
    font-weight: 600;
    color: #e4e4e7;
    font-variant-numeric: tabular-nums;
  }

  .profile-identity {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 6px;
    font-size: 10.5px;
  }

  .profile-class {
    padding: 1px 6px;
    border-radius: 999px;
    background: rgba(148, 163, 184, 0.16);
    color: #cbd5e1;
    font-weight: 600;
  }

  .profile-class[data-class='public_office'] {
    background: rgba(59, 130, 246, 0.18);
    color: #93c5fd;
  }

  .office-status {
    padding: 1px 6px;
    border-radius: 999px;
    background: rgba(239, 68, 68, 0.16);
    color: #fca5a5;
    font-weight: 600;
  }

  .profile-quals {
    color: #a1a1aa;
  }

  .profile-next {
    font-size: 11px;
    color: #a1a1aa;
  }

  .publish-entry {
    padding: 10px 12px;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    border-left: 3.5px solid hsl(var(--phone-accent));
    background: rgba(59, 130, 246, 0.06);
  }

  .publish-copy {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .publish-title {
    font-size: 12.5px;
    font-weight: 700;
    color: #f4f4f5;
  }

  .publish-hint {
    font-size: 10.5px;
    color: #a1a1aa;
  }

  .publish-btn {
    padding: 7px 12px;
    font-size: 11.5px;
    white-space: nowrap;
  }

  .profile-contracts {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    gap: 2px 6px;
    font-size: 10.5px;
    line-height: 1.5;
  }

  .contracts-label { color: #a1a1aa; }
  .contracts-names { color: #bfdbfe; }
  .contracts-names.muted { color: #9ca3af; }
  .contracts-next { margin-left: auto; color: #a1a1aa; }

  .contracts-card {
    padding: 10px 12px;
    border-radius: 10px;
    background: rgba(255, 255, 255, 0.04);
    border: 1px solid rgba(255, 255, 255, 0.08);
    display: flex;
    flex-direction: column;
    gap: 6px;
  }

  .contract-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 5px; }
  .contract-row { display: flex; align-items: baseline; gap: 8px; font-size: 11.5px; }
  .contract-row.locked { opacity: 0.5; filter: grayscale(1); }
  .contract-name { font-weight: 600; color: #f4f4f5; }
  .contract-req { font-size: 10.5px; color: #a1a1aa; }
  .contract-state { margin-left: auto; font-size: 10.5px; font-weight: 600; }
  .contract-state.unlocked { color: #86efac; }
  .contract-state.locked { color: #fca5a5; }

  .success-banner {
    background: rgba(34, 197, 94, 0.15);
    border: 1px solid rgba(34, 197, 94, 0.3);
    color: #22c55e;
    padding: 8px 12px;
    border-radius: 8px;
    font-size: 12px;
    font-weight: 600;
  }

  .err-banner {
    background: rgba(239, 68, 68, 0.15);
    border: 1px solid rgba(239, 68, 68, 0.3);
    color: #ef4444;
    padding: 8px 12px;
    border-radius: 8px;
    font-size: 12px;
    font-weight: 600;
  }

  /* List */
  .tasks-list {
    display: flex;
    flex-direction: column;
    gap: 12px;
  }

  .task-card {
    padding: 14px;
    display: flex;
    flex-direction: column;
    gap: 8px;
    background: rgba(255, 255, 255, 0.02);
    border: 1px solid rgba(255, 255, 255, 0.05);
  }

  .task-card.taken {
    opacity: 0.8;
  }

  .task-card.completed {
    opacity: 0.6;
    border-color: rgba(34, 197, 94, 0.2);
  }

  .task-header {
    display: flex;
    justify-content: space-between;
    align-items: center;
  }

  .task-tag {
    font-size: 8px;
    font-weight: 800;
    letter-spacing: 0.8px;
    padding: 3px 8px;
    border-radius: 4px;
    background: rgba(255, 255, 255, 0.08);
  }

  .open .task-tag {
    background: rgba(245, 158, 11, 0.15);
    color: #f59e0b;
  }

  .taken .task-tag {
    background: rgba(59, 130, 246, 0.15);
    color: #3b82f6;
  }

  .completed .task-tag {
    background: rgba(34, 197, 94, 0.15);
    color: #22c55e;
  }

  .task-reward {
    font-size: 15px;
    font-weight: 700;
    color: #22c55e;
  }

  .task-title {
    font-size: 14.5px;
    font-weight: 700;
  }

  .task-desc {
    margin: 0;
    font-size: 12px;
    line-height: 1.45;
    color: #999;
  }

  .task-actions {
    margin-top: 6px;
  }

  .accept-btn {
    width: 100%;
    padding: 9px 0;
    font-size: 12.5px;
  }

  .status-indicator {
    padding: 8px 12px;
    border-radius: 10px;
    font-size: 12px;
    font-weight: 600;
    text-align: center;
    border: 1px solid rgba(255, 255, 255, 0.05);
  }

  .taken-by-me {
    background: rgba(59, 130, 246, 0.12);
    color: #3b82f6;
    border-color: rgba(59, 130, 246, 0.2);
  }

  .taken-by-other {
    background: rgba(255, 255, 255, 0.03);
    color: #666;
  }

  .completed {
    background: rgba(34, 197, 94, 0.1);
    color: #22c55e;
    border-color: rgba(34, 197, 94, 0.2);
  }

  .empty-state {
    text-align: center;
    padding: 40px 10px;
    color: #555;
    font-size: 13.5px;
  }
</style>
