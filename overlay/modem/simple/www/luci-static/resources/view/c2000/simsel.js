'use strict';
'require view';
'require fs';
'require ui';

/*
 * SIM 卡切换（simple / 5g-up 方案）
 *
 * 只调用板级助手 /usr/sbin/c2000-simsel：
 *   - switch-start <slot>  后台写 cpe-sel0 + 跑 SCICHG/HVSST/CFUN 序列
 *   - switch-status        读取后台切卡进度（state=running|done|idle）
 *   - reconnect            重启 /etc/init.d/5g-up，让 NDIS 拨号重新走一遍
 *
 * 一次切卡在模组上要跑 20–40 秒，超过 LuCI 的 20 秒 RPC 超时，也会撞上
 * rpcd 的 30 秒 exec 超时；所以这里不能同步等待，必须后台执行 + 轮询。
 *
 * 卡槽编号沿用厂商/Mwrt：0=外置 SIM1，6=外置 SIM2，1=内置 eSIM。
 * 页面按实机标注：正面卡槽是外置 SIM2，背面是外置 SIM1。
 * 模组没有查询物理卡槽的 AT 命令，页面只读 /etc/config/c2000-simsel
 * 里的缓存值，加载时不做任何 AT 探测；因此当前卡槽也允许重新点击切换。
 */

var HELPER = '/usr/sbin/c2000-simsel';

var SLOTS = [
	{ id: '0', label: '外置 SIM1（背面卡槽）' },
	{ id: '6', label: '外置 SIM2（正面卡槽）' },
	{ id: '1', label: '内置 eSIM' }
];

function parseStatus(out) {
	var st = {};
	(out || '').split(/\n/).forEach(function (line) {
		var m = line.match(/^([a-z_]+)=(.*)$/);
		if (m) st[m[1]] = m[2];
	});
	return st;
}

function readStatus() {
	return fs.exec(HELPER, [ 'status' ]).then(function (res) {
		if (!res || res.code !== 0)
			throw new Error((res && (res.stderr || res.stdout)) || '无法读取 SIM 状态');
		return parseStatus(res.stdout);
	});
}

return view.extend({
	load: function () {
		return readStatus().catch(function () {
			return { supported: '0' };
		});
	},

	render: function (st) {
		var self = this;
		var supported = st && st.supported === '1';

		var container = E('div', { 'class': 'cbi-map' });
		container.appendChild(E('h2', {}, 'SIM 卡切换'));

		container.appendChild(E('div', { 'class': 'cbi-map-descr' },
			'华为模组无法查询当前卡槽，下方“当前卡槽”显示可能不准确'));

		if (!supported) {
			container.appendChild(E('div', { 'class': 'alert-message error' },
				'未检测到 C2000-MAX 切卡助手（/usr/sbin/c2000-simsel）。' +
				'请确认当前固件是 C2000-MAX 的 simple 变体，且 DTS 已使用 gpio-export。'));
			return container;
		}

		var switchSection = E('div', { 'class': 'cbi-section' });
		switchSection.appendChild(E('h3', {}, '选择卡槽'));
		var grid = E('div', { 'style': 'display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:12px;' });
		var slotCards = {};

		SLOTS.forEach(function (slot) {
			var active = String(st.slot) === slot.id;
			var card = E('div', {
				'style': 'border:1px solid ' + (active ? '#2b8a3e' : 'rgba(127,127,127,.35)') +
					';border-radius:12px;padding:12px;' + (active ? 'background:rgba(43,138,62,.08);' : '')
			});
			var button = E('button', {
				'class': 'btn cbi-button' + (active ? ' cbi-button-positive' : ' cbi-button-action'),
				'style': 'min-width:7.5em;',
				'data-active': active ? '1' : '0',
				'click': function (ev) {
					ev.preventDefault();
					return self.switchTo(slot);
				},
				'mouseenter': function (ev) {
					if (ev.currentTarget.getAttribute('data-active') === '1')
						ev.currentTarget.textContent = '重新执行切换';
				},
				'mouseleave': function (ev) {
					if (ev.currentTarget.getAttribute('data-active') === '1')
						ev.currentTarget.textContent = '当前卡槽';
				}
			}, active ? '当前卡槽' : '切换到此卡槽');

			card.appendChild(E('div', { 'style': 'font-weight:700;margin-bottom:10px;' }, slot.label));
			card.appendChild(button);
			slotCards[slot.id] = { card: card, button: button };
			grid.appendChild(card);
		});

		self.slotCards = slotCards;
		switchSection.appendChild(grid);
		container.appendChild(switchSection);

		return container;
	},

	/* Repaint the card highlight after a switch without reloading the page. */
	paintSlot: function (slotId) {
		var self = this;

		if (!self.slotCards)
			return;

		SLOTS.forEach(function (slot) {
			var ref = self.slotCards[slot.id];
			if (!ref)
				return;

			var active = String(slotId) === slot.id;

			ref.card.style.border = '1px solid ' + (active ? '#2b8a3e' : 'rgba(127,127,127,.35)');
			ref.card.style.background = active ? 'rgba(43,138,62,.08)' : '';
			ref.button.className = 'btn cbi-button' + (active ? ' cbi-button-positive' : ' cbi-button-action');
			ref.button.setAttribute('data-active', active ? '1' : '0');
			ref.button.textContent = active ? '当前卡槽' : '切换到此卡槽';
		});
	},

	switchTo: function (slot) {
		var self = this;

		/*
		 * 本版本 LuCI 的 ui.showModal(title, children, ...classes) 不再接受
		 * 第三个“按钮数组”参数，按钮要作为 children 的一部分传入。
		 */
		ui.showModal('切换 SIM 卡', [
			E('p', {}, '确定切换到「' + slot.label + '」？'),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'btn', 'click': ui.hideModal }, '取消'),
				' ',
				E('button', {
					'class': 'btn cbi-button cbi-button-action',
					'click': function (ev) {
						ev.preventDefault();
						ui.hideModal();
						return self.doSwitch(slot);
					}
				}, '确定切换')
			])
		]);
	},

	/* Poll the helper until the background switch publishes a result. */
	waitForSwitch: function () {
		var tries = 0;

		return new Promise(function (resolve, reject) {
			function poll() {
				fs.exec(HELPER, [ 'switch-status' ]).then(function (res) {
					var st = parseStatus(res && res.stdout);

					if (st.state === 'running') {
						if (++tries > 90) {
							reject(new Error('等待切卡结果超时，请刷新页面查看'));
							return;
						}
						window.setTimeout(poll, 2000);
						return;
					}

					if (st.state !== 'done') {
						reject(new Error('切卡进程没有启动'));
						return;
					}

					resolve({
						code: parseInt(st.rc, 10),
						msg: st.msg || ''
					});
				}).catch(reject);
			}

			poll();
		});
	},

	doSwitch: function (slot) {
		var self = this;

		ui.showModal('正在切换 SIM 卡', [
			E('p', { 'class': 'spinning' }, '正在执行切卡指令，约需 15–30 秒…')
		]);

		return fs.exec(HELPER, [ 'switch-start', slot.id ]).then(function (res) {
			var code = res ? res.code : -1;
			var out = (res && (res.stdout || res.stderr) || '').trim();

			if (code === 4)
				throw new Error('已有切卡任务正在执行，请稍后再试');
			if (code !== 0)
				throw new Error(out || '切卡失败');

			return self.waitForSwitch();
		}).then(function (result) {
			/* 3 = the slot was applied but the target has no SIM.  Keep the
			 * selection and show a warning; do not roll back. */
			if (result.code === 3) {
				ui.hideModal();
				self.paintSlot(slot.id);
				ui.addNotification(null, E('p', {},
					'已切换到「' + slot.label + '」，但目标卡槽没有检测到 SIM。' +
					'插入 SIM 后请重新选择该卡槽。'),
					'warning');
				return;
			}
			if (result.code !== 0)
				throw new Error(result.msg || '切卡失败');

			return fs.exec(HELPER, [ 'reconnect' ]).then(function () {
				ui.hideModal();
				self.paintSlot(slot.id);
				ui.addNotification(null, E('p', {},
					'已切换到「' + slot.label + '」，正在重新拨号；约 30 秒后网络会恢复。'),
					'info');
			});
		}).catch(function (err) {
			ui.hideModal();
			ui.addNotification(null, E('p', {},
				'切换失败：' + (err && err.message ? err.message : err)), 'error');
		});
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
