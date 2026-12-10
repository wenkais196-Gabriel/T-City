<script lang="ts">
  // 产业 App —— custom-industry 的手机入口（S5 只读 + W1 卖出/雇工位 + #427 建厂）。
  //
  // 权限只有一个来源：服务端快照里的 isBoss。普通成员只读；Boss 才渲染按钮。
  // 但这只是展示：所有写动作仍由 custom-industry 复验成员身份 + Boss
  // （NUI 隐藏 ≠ 权限）。
  //
  // 钱只认服务端：卖出走 snapshot_estimate（只读）→ 确认 → sell；
  // 建设施只发 orgId + facilityType，价格 / 能否购买由快照与服务端算。
  // 前端不乘单价、不猜收益，也不给服务端传价格/金额/工位号。
  import { onMount } from 'svelte';
  import { queryApp, appAction } from '../stores/apps';

  type Phase = {
    key: string;
    label: string;
    cycleNo: number;
    endsAt: number;
    productionMultiplier: number;
    priceMultiplier: number;
    quotaMultiplier: number;
    purchasable: boolean;
  };
  type Facility = {
    built: boolean;
    // 未建厂时服务端只给这三个字段（#427）；已建厂时 buildCost/buildBlocked 不存在。
    buildCost?: number;
    buildBlocked?: string | null;
    type: string;
    label: string;
    level: number;
    maxLevel: number;
    workstations: number;
    workstationCap: number;
    stock: number;
    stockLevel: number;
    stockMaxLevel: number;
    stockCap: number;
    nextStockUpgradeCost: number | null;
    stockUpgradeBlocked: string | null;
    nextWorkstationCost: number | null;
    hireBlocked: string | null;
  };
  type Demand = {
    item: string;
    unitPrice: number;
    globalTotal: number;
    globalUsed: number;
    globalRemaining: number;
    orgCap: number;
    orgUsed: number;
    orgRemaining: number;
  };
  type Sellable = { maxQty: number; blocked: string | null };
  // P1 两时钟（#428）：全部由服务端投影，前端只渲染，不判季节、不重算倍率。
  type Season = {
    key: string;
    label: string;
    no: number;
    weekIndex: number;
    startedAt: number;
    endsAt: number;
    production: number;
    price: number;
    quota: number;
    purchasable: boolean;
  };
  type Quarter = { no: number; endsAt: number; weeksPerQuarter: number };
  // #430：金库流水的只读行（服务端已裁好字段，前端只渲染）。
  type LedgerRow = { delta: number; balanceAfter: number; reason: string; at: string };
  // 服务端快照的只读展示字段：额度/已提/税率都不参与前端判定（服务端复验）。
  type Treasury = {
    weeklyQuota: number;
    withdrawnThisWeek: number;
    taxRate: number;
    hasAccount?: boolean;
    ledger?: LedgerRow[];
  };
  type Snapshot = {
    orgId: string;
    orgLabel: string;
    gradeName: string;
    isBoss: boolean;
    balance: number;
    producedUnits: number;
    phase?: Phase;
    season?: Season;
    quarter?: Quarter;
    facility?: Facility;
    demand?: Demand;
    sellable?: Sellable;
    treasury?: Treasury;
  };
  type SnapshotData = {
    rows: Record<string, unknown>[];
    count: number;
    snapshot?: Snapshot;
    error?: string;
  };
  type Estimate = {
    ok: boolean;
    qty: number;
    unitPrice: number;
    revenue: number;
    blocked: string | null;
    maxQty: number;
    error?: string;
  };
  type EstimateData = { ok: boolean; estimate?: Estimate; error?: string };
  type SellResult = { qty?: number; revenue?: number };
  type HireResult = { cost?: number; workstations?: number };
  type StockUpgradeResult = { cost?: number; stock_level?: number; stock_cap?: number };
  type WithdrawResult = { amount?: number; net?: number; tax?: number };
  type DepositResult = { amount?: number; balance?: number; created?: boolean };
  type BuildResult = { cost?: number };

  // 未建厂快照不携带设施类型（设施还不存在）；当前配置只有 mine 一种。
  // 服务端会用 facilityType 再校验一次是否存在于 Config.Industry.Facilities。
  const BUILD_FACILITY_TYPE = 'mine';

  // 与服务端错误码一一对应；未知码原样显示，不折叠成「失败」。
  const BLOCK_TEXT: Record<string, string> = {
    stock: '库存不足',
    org_cap: '本组织配额已用完',
    demand: '全服配额已用完',
    none: '当前不可卖出',
    cap: '工位已满',
    cap_reached: '工位已满',
    max_level: '库存已满级',
    funds: '金库余额不足',
    insufficient_funds: '金库余额不足',
    phase: '当前阶段不可购置',
    purchases_closed: '当前阶段不可购置',
    not_built: '尚未建设施',
    already_built: '设施已存在',
    bad_type: '设施类型无效',
    not_boss: '只有 Boss 能操作',
    not_member: '不是该组织成员',
    conflict: '工位状态已变化，请重试',
    bad_org: '组织无效',
    bad_qty: '数量无效',
    stock_empty: '库存不足',
    org_cap_reached: '本组织配额已用完',
    demand_exhausted: '全服配额已用完',
    unavailable: '产业服务不可用',
    disabled: '产业未开放',
    db_error: '服务端读取失败',
    bad_request: '请求无效',
    timeout: '请求超时',
    no_response: '服务端未响应',
    resource_stopped: '资源已停止',
    action_failed: '服务端处理异常',
    action_rejected: '操作被拒绝',
    // #451：四个写动作在服务端有冷却，被拒时给一句人话，不要让玩家看到裸错误码。
    rate_limited: '操作太快，请稍后再试',
  };

  let snapshot = $state<Snapshot | null>(null);
  let loading = $state(false);
  let error = $state('');
  let feedback = $state('');

  let sellQty = $state(1);
  let estimate = $state<Estimate | null>(null);
  let estimateFor = $state<number | null>(null);
  let estimating = $state(false);
  let selling = $state(false);
  let building = $state(false);
  let hiring = $state(false);
  let upgrading = $state(false);
  let withdrawAmount = $state(1000);
  let withdrawing = $state(false);
  let depositAmount = $state(1000);
  let depositing = $state(false);

  const facility = $derived(snapshot?.facility ?? null);
  const demand = $derived(snapshot?.demand ?? null);
  const phase = $derived(snapshot?.phase ?? null);
  const season = $derived(snapshot?.season ?? null);
  const quarter = $derived(snapshot?.quarter ?? null);

  // 倒计时只做展示：endsAt 是服务端给的 epoch 秒，前端每秒刷新，不据此判权威。
  let nowSeconds = $state(Math.floor(Date.now() / 1000));
  const seasonCountdown = $derived.by(() => {
    if (!season) return '';
    const total = Math.max(0, Math.floor(season.endsAt - nowSeconds));
    return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, '0')}`;
  });
  const isBoss = $derived(snapshot?.isBoss === true);
  const maxQty = $derived(Math.max(0, snapshot?.sellable?.maxQty ?? 0));
  const sellBlocked = $derived(snapshot?.sellable?.blocked ?? null);
  const hireBlocked = $derived(facility?.hireBlocked ?? null);
  // 未建厂快照的 buildBlocked 由服务端算（not_boss / purchases_closed / funds）；
  // 前端只据此禁用按钮，不复制任何判定。
  const canBuild = $derived(
    facility !== null
      && facility.built === false
      && facility.buildCost != null
      && !facility.buildBlocked
      && !building,
  );
  const canConfirm = $derived(
    estimate !== null && estimate.ok === true && estimateFor === sellQty && !selling,
  );

  const treasury = $derived(snapshot?.treasury ?? null);
  const ledgerRows = $derived(treasury?.ledger ?? []);
  // 金库流水的 reason 是服务端枚举；未知值原样显示，不要静默吞掉（便于发现新来源）。
  const LEDGER_TEXT: Record<string, string> = {
    deposit: '存入',
    withdraw: '提取',
    'withdraw-rollback': '提取失败回滚',
    sale: '销售入账',
    'quarter-starter': '季度起跑金',
    'settlement-clear': '季度结算清零',
    distribute: '结算分配合计',
    grant: '运营补录',
  };
  function ledgerReasonText(reason: string): string {
    return LEDGER_TEXT[reason] ?? reason;
  }
  const withdrawRemaining = $derived(
    Math.max(0, (treasury?.weeklyQuota ?? 0) - (treasury?.withdrawnThisWeek ?? 0)),
  );
  // 展示层的禁用原因；真正的额度/税/Boss 判定仍由服务端复验（NUI 隐藏 ≠ 权限）。
  const withdrawBlocked = $derived.by(() => {
    if (!isBoss) return '只有 Boss 能提现';
    if (!treasury) return '提现信息不可用';
    if (withdrawRemaining <= 0) return '本周提现额度已用完';
    const amount = Math.floor(Number(withdrawAmount));
    if (!Number.isFinite(amount) || amount < 1) return '金额必须是正整数';
    if (amount > withdrawRemaining) return `超过本周剩余额度 ${money(withdrawRemaining)}`;
    return '';
  });
  // #430：存款没有税额也没有额度，唯一的客户端校验是「正整数」——其余全在服务端。
  const depositBlocked = $derived.by(() => {
    if (!isBoss) return '只有 Boss 能存款';
    if (!snapshot) return '快照未就绪';
    const amount = Math.floor(Number(depositAmount));
    if (!Number.isFinite(amount) || amount < 1) return '金额必须是正整数';
    return '';
  });
  const canDeposit = $derived(depositBlocked === '' && !depositing);

  // 与服务端 Treasury.TaxFor 同一取整：floor(amount × rate + 1e-9)，仅作预估。
  const withdrawNet = $derived.by(() => {
    const amount = Math.floor(Number(withdrawAmount));
    if (!treasury || !Number.isFinite(amount) || amount < 1) return 0;
    const tax = Math.min(amount, Math.max(0, Math.floor(amount * treasury.taxRate + 1e-9)));
    return amount - tax;
  });
  const canWithdraw = $derived(withdrawBlocked === '' && !withdrawing);

  function blockText(code: string | null | undefined): string {
    if (!code) return '';
    return BLOCK_TEXT[code] ?? code;
  }

  // 只做千分位展示；金额本身全部来自服务端。
  function money(value: number | null | undefined): string {
    const amount = Number(value);
    return Number.isFinite(amount) ? `$${amount.toLocaleString('zh-CN')}` : '—';
  }

  // 倍率只做两位小数格式化；数值本身全部来自服务端快照。
  function multiplier(value: number | null | undefined): string {
    const amount = Number(value);
    return Number.isFinite(amount) ? amount.toFixed(2) : '—';
  }

  function resetEstimate() {
    estimate = null;
    estimateFor = null;
  }

  async function load() {
    loading = true;
    error = '';
    const res = await queryApp('industry', 'snapshot');
    const data = res.data as SnapshotData | undefined;
    if (res.success && data?.snapshot) {
      const next = data.snapshot;
      snapshot = next;
      const nextMax = Math.max(0, next.sellable?.maxQty ?? 0);
      if (nextMax > 0 && sellQty > nextMax) sellQty = Math.max(1, nextMax);
      resetEstimate();
    } else {
      snapshot = null;
      error = res.error || data?.error || 'load_failed';
    }
    loading = false;
  }

  function onQtyInput(event: Event) {
    const value = Number((event.currentTarget as HTMLInputElement).value);
    sellQty = Number.isFinite(value) ? Math.max(1, Math.floor(value)) : 1;
    // 数量变了，旧报价作废，避免拿 A 的报价确认 B。
    resetEstimate();
  }

  async function requestEstimate() {
    if (!isBoss || !snapshot) return;
    estimating = true;
    feedback = '';
    resetEstimate();
    const qty = Math.max(1, Math.floor(sellQty));
    const res = await queryApp('industry', 'snapshot_estimate', {
      orgId: snapshot.orgId,
      qty,
    });
    const data = res.data as EstimateData | undefined;
    if (res.success && data?.estimate) {
      estimate = data.estimate;
      estimateFor = qty;
    } else {
      feedback = `估价失败：${blockText(res.error || data?.error)}`;
    }
    estimating = false;
  }

  async function confirmSale() {
    if (!canConfirm || !estimate || !snapshot) return;
    selling = true;
    feedback = '';
    const res = await appAction('industry', 'sell', {
      orgId: snapshot.orgId,
      qty: estimate.qty,
    });
    if (res.success) {
      const sold = res.data as SellResult;
      feedback = `已卖出 ${sold.qty ?? estimate.qty} 件，入账 ${money(sold.revenue)}`;
      resetEstimate();
      await load();
    } else {
      feedback = `卖出失败：${blockText(res.error)}`;
    }
    selling = false;
  }

  async function buildFacility() {
    if (!snapshot || !canBuild) return;
    building = true;
    feedback = '';
    // 只发 orgId + facilityType：价格、购置窗口与 Boss 判定都由服务端复验。
    const res = await appAction('industry', 'build', {
      orgId: snapshot.orgId,
      facilityType: BUILD_FACILITY_TYPE,
    });
    if (res.success) {
      const built = res.data as BuildResult;
      feedback = typeof built.cost === 'number'
        ? `已建设施，花费 ${money(built.cost)}`
        : '已建设施';
      // 设施状态必须回服务端快照回读，不在本地拼接。
      await load();
    } else {
      feedback = `建设失败：${blockText(res.error)}`;
    }
    building = false;
  }

  async function hire() {
    if (!isBoss || !snapshot || hiring || hireBlocked) return;
    hiring = true;
    feedback = '';
    const res = await appAction('industry', 'hire', { orgId: snapshot.orgId });
    if (res.success) {
      const hired = res.data as HireResult;
      feedback = `已雇工位 #${hired.workstations ?? '?'}，花费 ${money(hired.cost)}`;
      await load();
    } else {
      feedback = `雇工位失败：${blockText(res.error)}`;
    }
    hiring = false;
  }

  function onDepositInput(event: Event) {
    const value = Number((event.currentTarget as HTMLInputElement).value);
    depositAmount = Number.isFinite(value) ? Math.max(0, Math.floor(value)) : 0;
  }

  async function depositFunds() {
    if (!isBoss || !snapshot || !canDeposit) return;
    const amount = Math.floor(Number(depositAmount));
    depositing = true;
    feedback = '';
    // 只发 orgId + amount：Boss 判定、自助开户、扣款与失败退款都在服务端。
    const res = await appAction('industry', 'deposit', { orgId: snapshot.orgId, amount });
    if (res.success) {
      const result = res.data as DepositResult;
      feedback = result.created
        ? `已存入 ${money(amount)}，金库账户已开立`
        : `已存入 ${money(amount)}`;
      // 余额与流水都从服务端快照回读，不在本地累加。
      await load();
    } else {
      feedback = `存款失败：${blockText(res.error)}`;
    }
    depositing = false;
  }

  function onWithdrawInput(event: Event) {
    const value = Number((event.currentTarget as HTMLInputElement).value);
    withdrawAmount = Number.isFinite(value) ? Math.max(0, Math.floor(value)) : 0;
  }

  async function withdrawFunds() {
    if (!isBoss || !snapshot || !treasury || !canWithdraw) return;
    const amount = Math.floor(Number(withdrawAmount));
    withdrawing = true;
    feedback = '';
    // 只发 orgId + amount：税后金额是展示预估，服务端用同一函数重新算并复验。
    const res = await appAction('industry', 'withdraw', { orgId: snapshot.orgId, amount });
    if (res.success) {
      const result = res.data as WithdrawResult;
      const net = typeof result.net === 'number' ? result.net : withdrawNet;
      feedback = `已提现，税后到账 ${money(net)}`;
      // 已提额度必须回服务端快照回读，不在本地累加。
      await load();
    } else {
      feedback = `提现失败：${blockText(res.error)}`;
    }
    withdrawing = false;
  }

  async function upgradeStock() {
    if (!isBoss || !snapshot || !facility || upgrading) return;
    if (facility.nextStockUpgradeCost == null) return;
    upgrading = true;
    feedback = '';
    // 只发 orgId：价格 / 新等级 / 新上限都由服务端算，刷新后从快照回读。
    const res = await appAction('industry', 'upgrade_stock', { orgId: snapshot.orgId });
    if (res.success) {
      const upgraded = res.data as StockUpgradeResult;
      await load();
      const cap = upgraded.stock_cap ?? snapshot?.facility?.stockCap;
      feedback = `库存上限已升级${cap == null ? '' : `为 ${cap}`}`;
    } else {
      feedback = `升级库存失败：${blockText(res.error)}`;
    }
    upgrading = false;
  }

  onMount(() => {
    void load();
    // 倒计时每秒重算一次；只是页面展示，服务端仍持有权威时间。
    const timer = setInterval(() => {
      nowSeconds = Math.floor(Date.now() / 1000);
    }, 1000);
    return () => clearInterval(timer);
  });
</script>

<div class="industry-app app-transition">
  <header class="industry-head">
    <span class="industry-icon">⛏️</span>
    <div>
      <h2>{snapshot?.orgLabel ?? '产业'}</h2>
      <p class="industry-sub">
        {#if snapshot}
          {snapshot.gradeName || '成员'} · {snapshot.isBoss ? 'Boss' : '成员'}
          {#if phase} · 周期 {phase.cycleNo} · {phase.label}{/if}
        {:else}
          产业快照
        {/if}
      </p>
    </div>
    <button class="refresh-btn" onclick={load} disabled={loading}>刷新</button>
  </header>

  {#if loading && !snapshot}
    <p class="empty">加载中…</p>
  {:else if error}
    <p class="err">加载失败：{blockText(error)}</p>
  {:else if !snapshot}
    <p class="empty">暂时没有产业信息</p>
  {:else}
    {#if season && quarter}
      <!-- 季节条：季节名 + 距季末倒计时 + 三倍率 + 季度进度。全部来自服务端快照。 -->
      <section class="season-bar {season.key === 'winter' ? 'season-winter' : ''}">
        <div class="season-top">
          <b class="season-label">{season.label}季</b>
          <span class="season-clock">距季末 {seasonCountdown}</span>
        </div>
        <div class="season-meta">
          第 {quarter.no} 季度 · 第 {season.weekIndex}/{quarter.weeksPerQuarter} 周
        </div>
        <div class="season-multipliers">
          <span>产 ×{multiplier(season.production)}</span>
          <span>价 ×{multiplier(season.price)}</span>
          <span>配额 ×{multiplier(season.quota)}</span>
        </div>
        {#if season.key === 'winter'}
          <p class="season-note">冬季：产不出、卖得掉、价高、不能建</p>
        {/if}
      </section>
    {/if}

    <section class="card identity">
      <div class="kv"><span>组织</span><b>{snapshot.orgLabel}</b></div>
      <div class="kv"><span>职级</span><b>{snapshot.gradeName || '—'}</b></div>
      <div class="kv"><span>金库余额</span><b>{money(snapshot.balance)}</b></div>
      {#if phase}
        <div class="kv">
          <span>阶段</span>
          <b>{phase.label} · 生产 ×{phase.productionMultiplier} · 售价 ×{phase.priceMultiplier}</b>
        </div>
      {/if}
    </section>

    <section class="card action-card deposit-card">
      <h3>金库</h3>
      {#if !isBoss}
        <p class="note">只有 Boss 可以向金库存入。</p>
      {:else}
        <p class="note">
          {treasury && treasury.hasAccount === false
            ? '账户尚未开立，首次存入会自动开户。'
            : '从个人银行转入，立即到账。'}
        </p>
        <div class="deposit-row">
          <input
            id="industry-deposit-amount"
            type="number"
            min="1"
            step="1"
            aria-label="存入金额"
            value={depositAmount}
            oninput={onDepositInput}
            disabled={depositing}
          />
          <button class="primary deposit-btn" onclick={depositFunds} disabled={!canDeposit}>
            {depositing ? '存入中…' : '存入'}
          </button>
        </div>
        {#if depositBlocked}<p class="note">{depositBlocked}</p>{/if}
      {/if}
      {#if ledgerRows.length > 0}
        <h4 class="ledger-title">最近流水</h4>
        <ul class="ledger">
          {#each ledgerRows as row}
            <li class="ledger-row">
              <span class="ledger-reason">{ledgerReasonText(row.reason)}</span>
              <b class:negative={row.delta < 0} class:positive={row.delta > 0}>
                {row.delta > 0 ? '+' : ''}{money(row.delta)}
              </b>
              <span class="ledger-balance">余 {money(row.balanceAfter)}</span>
            </li>
          {/each}
        </ul>
      {/if}
    </section>

    <section class="card action-card withdraw-card">
      <h3>提现</h3>
      {#if treasury}
        <div class="kv withdraw-quota">
          <span>本周已提</span>
          <b>{money(treasury.withdrawnThisWeek)} / 额度 {money(treasury.weeklyQuota)}</b>
        </div>
        <div class="kv">
          <span>税率</span><b>{Math.round(treasury.taxRate * 100)}%</b>
        </div>
        <div class="withdraw-row">
          <label for="industry-withdraw-amount">金额</label>
          <input
            id="industry-withdraw-amount"
            type="number"
            min="1"
            step="1"
            value={withdrawAmount}
            oninput={onWithdrawInput}
            disabled={!isBoss || withdrawRemaining <= 0}
          />
          <button class="primary withdraw-btn" onclick={withdrawFunds} disabled={!canWithdraw}>
            {withdrawing ? '提现中…' : '提现'}
          </button>
        </div>
        <div class="kv withdraw-net">
          <span>税后到账</span><b class="revenue">{money(withdrawNet)}</b>
        </div>
        <p class="hint">本周还可提 {money(withdrawRemaining)}</p>
        {#if withdrawBlocked}
          <p class="note">{withdrawBlocked}</p>
        {/if}
      {:else}
        <p class="note">提现信息不可用（服务端未返回额度）</p>
      {/if}
    </section>

    {#if !facility || facility.built === false}
      <section class="card action-card build-card">
        <h3>建设施</h3>
        <p class="note">尚未建设施。建成后即可生产、雇工位与销售。</p>
        {#if !facility || facility.buildCost == null}
          <p class="note">建设信息不可用（服务端未返回建设价格）</p>
        {:else}
          <div class="kv">
            <span>建设价格</span><b>{money(facility.buildCost)}</b>
          </div>
          {#if facility.buildBlocked}
            <p class="note">暂不可建设：{blockText(facility.buildBlocked)}</p>
            <button class="primary build-btn" disabled>建设施</button>
          {:else}
            <button class="primary build-btn" onclick={buildFacility} disabled={!canBuild}>
              {building ? '建设中…' : '建设施'}
            </button>
          {/if}
        {/if}
      </section>
    {:else}
      <section class="card">
        <h3>{facility.label} L{facility.level}/{facility.maxLevel}</h3>
        <div class="kv"><span>工位</span><b>{facility.workstations} / {facility.workstationCap}</b></div>
        <div class="kv"><span>库存</span><b>{facility.stock} / {facility.stockCap}</b></div>
        {#if facility.stockLevel != null}
          <div class="kv">
            <span>库存等级</span><b>L{facility.stockLevel} / {facility.stockMaxLevel}</b>
          </div>
        {/if}
        <div class="kv"><span>累计产出</span><b>{snapshot.producedUnits}</b></div>
        {#if demand}
          <div class="kv"><span>单位售价</span><b>{money(demand.unitPrice)}</b></div>
          <div class="kv"><span>全服配额</span><b>剩 {demand.globalRemaining} / {demand.globalTotal}</b></div>
          <div class="kv"><span>本组织配额</span><b>剩 {demand.orgRemaining} / {demand.orgCap}</b></div>
        {/if}
      </section>

      {#if !isBoss}
        <p class="note">只有 Boss 可以卖出、雇工位或提现。你可以查看当前库存、配额与提现额度。</p>
      {:else}
        <section class="card action-card">
          <h3>卖出</h3>
          {#if maxQty <= 0}
            <p class="note">现在不可卖出：{blockText(sellBlocked) || '库存或配额不足'}</p>
          {:else}
            <div class="sell-row">
              <label for="industry-qty">数量</label>
              <input
                id="industry-qty"
                type="number"
                min="1"
                max={maxQty}
                value={sellQty}
                oninput={onQtyInput}
              />
              <span class="hint">最多 {maxQty} 件</span>
              <button class="estimate-btn" onclick={requestEstimate} disabled={estimating || selling}>
                {estimating ? '估价中…' : '估价'}
              </button>
            </div>
            {#if estimate}
              <div class="estimate">
                {#if estimate.ok}
                  <div class="kv">
                    <span>报价</span>
                    <b>{estimate.qty} 件 × {money(estimate.unitPrice)}</b>
                  </div>
                  <div class="kv">
                    <span>预计入账</span>
                    <b class="revenue">{money(estimate.revenue)}</b>
                  </div>
                  {#if estimate.blocked}
                    <p class="note">注意：{blockText(estimate.blocked)}，实际只能卖 {estimate.qty} 件</p>
                  {/if}
                  <button class="primary" onclick={confirmSale} disabled={!canConfirm}>
                    {selling ? '卖出中…' : '确认卖出'}
                  </button>
                {:else}
                  <p class="err">不可卖出：{blockText(estimate.blocked || estimate.error)}</p>
                {/if}
              </div>
            {/if}
          {/if}
        </section>

        <section class="card action-card">
          <h3>雇工位</h3>
          <div class="kv">
            <span>下一个工位</span>
            <b>{facility.nextWorkstationCost == null ? '—' : money(facility.nextWorkstationCost)}</b>
          </div>
          {#if hireBlocked}
            <p class="note">暂不可雇：{blockText(hireBlocked)}</p>
          {:else}
            <button class="primary hire-btn" onclick={hire} disabled={hiring}>
              {hiring ? '办理中…' : '雇工位'}
            </button>
          {/if}
        </section>

        {#if facility.stockLevel != null}
          <section class="card action-card">
            <h3>库存升级</h3>
            <div class="kv">
              <span>当前上限</span><b>{facility.stockCap}</b>
            </div>
            {#if facility.nextStockUpgradeCost == null || facility.stockUpgradeBlocked === 'max_level'}
              <p class="note">库存已满级（L{facility.stockMaxLevel}）</p>
              <button class="primary stock-upgrade-btn" disabled>已满级</button>
            {:else}
              <div class="kv">
                <span>下一级价格</span><b>{money(facility.nextStockUpgradeCost)}</b>
              </div>
              {#if facility.stockUpgradeBlocked === 'funds'}
                <p class="note">金库余额不足</p>
              {/if}
              <button
                class="primary stock-upgrade-btn"
                onclick={upgradeStock}
                disabled={upgrading || facility.stockUpgradeBlocked === 'funds'}
              >
                {upgrading ? '升级中…' : '升级库存上限'}
              </button>
            {/if}
          </section>
        {/if}
      {/if}
    {/if}
  {/if}

  {#if feedback}<p class="feedback">{feedback}</p>{/if}
</div>

<style>
  .industry-app { padding: 16px; color: #e8edf5; height: 100%; overflow-y: auto; box-sizing: border-box; }
  .industry-head { display: flex; align-items: center; gap: 10px; margin-bottom: 12px; }
  .industry-icon { font-size: 26px; }
  .industry-head h2 { font-size: 16px; margin: 0; }
  .industry-sub { margin: 2px 0 0; font-size: 11px; opacity: 0.65; }
  .refresh-btn { margin-left: auto; font-size: 11px; padding: 6px 10px; border-radius: 8px; border: 1px solid rgba(255, 255, 255, 0.2); background: rgba(255, 255, 255, 0.08); color: inherit; }
  .season-bar { background: linear-gradient(135deg, rgba(37, 99, 235, 0.28), rgba(255, 255, 255, 0.06)); border: 1px solid rgba(147, 197, 253, 0.3); border-radius: 12px; padding: 9px 12px; margin-bottom: 10px; }
  .season-winter { background: linear-gradient(135deg, rgba(59, 130, 246, 0.38), rgba(255, 255, 255, 0.05)); }
  .season-top { display: flex; align-items: baseline; justify-content: space-between; gap: 8px; }
  .season-label { font-size: 15px; }
  .season-clock { font-size: 12px; opacity: 0.8; font-variant-numeric: tabular-nums; }
  .season-meta { margin-top: 2px; font-size: 11px; opacity: 0.65; }
  .season-multipliers { display: flex; gap: 12px; margin-top: 6px; font-size: 12px; }
  .season-note { margin: 6px 0 0; font-size: 11px; color: #fbbf24; line-height: 1.4; }
  .card { background: rgba(255, 255, 255, 0.06); border-radius: 12px; padding: 10px 12px; margin-bottom: 10px; }
  .card h3 { font-size: 13px; margin: 0 0 8px; }
  .kv { display: flex; align-items: baseline; gap: 10px; padding: 3px 0; font-size: 12px; }
  .kv span { opacity: 0.6; }
  .kv b { margin-left: auto; font-weight: 600; text-align: right; }
  .revenue { color: #86efac; }
  .note { font-size: 11px; color: #fbbf24; margin: 6px 0 0; line-height: 1.45; }
  .sell-row, .withdraw-row { display: flex; align-items: center; gap: 8px; }
  .sell-row label, .withdraw-row label { font-size: 12px; opacity: 0.75; }
  .sell-row input, .withdraw-row input { width: 72px; border-radius: 8px; border: 1px solid rgba(255, 255, 255, 0.18); background: rgba(0, 0, 0, 0.25); color: inherit; padding: 7px 8px; font-size: 12px; }
  .withdraw-row .withdraw-btn { margin-left: auto; }
  .deposit-row { display: flex; align-items: center; gap: 8px; margin-top: 6px; }
  .deposit-row input { flex: 1; border-radius: 8px; border: 1px solid rgba(255, 255, 255, 0.18); background: rgba(0, 0, 0, 0.25); color: inherit; padding: 7px 8px; font-size: 12px; }
  .ledger-title { font-size: 12px; font-weight: 600; margin: 12px 0 6px; opacity: 0.8; }
  .ledger { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 4px; }
  .ledger-row { display: flex; align-items: baseline; gap: 8px; font-size: 11px; }
  .ledger-reason { opacity: 0.7; min-width: 88px; }
  .ledger-row b { font-variant-numeric: tabular-nums; }
  .ledger-row b.positive { color: #86efac; }
  .ledger-row b.negative { color: #fca5a5; }
  .ledger-balance { margin-left: auto; opacity: 0.55; font-variant-numeric: tabular-nums; }
  .withdraw-net { margin-top: 6px; }
  .hint { font-size: 11px; opacity: 0.55; }
  .estimate { margin-top: 8px; padding-top: 8px; border-top: 1px solid rgba(255, 255, 255, 0.08); }
  .primary { border: 0; border-radius: 9px; padding: 7px 14px; background: #2563eb; color: #fff; font-size: 12px; }
  .primary:disabled { opacity: 0.55; }
  .estimate-btn { margin-left: auto; border: 1px solid rgba(255, 255, 255, 0.2); border-radius: 9px; padding: 6px 12px; background: transparent; color: inherit; font-size: 12px; }
  .estimate .primary, .hire-btn, .build-card .build-btn { margin-top: 8px; }
  .empty, .err { font-size: 12px; opacity: 0.7; }
  .err { color: #fca5a5; }
  .feedback { font-size: 11px; opacity: 0.85; margin: 6px 0 0; }
</style>
