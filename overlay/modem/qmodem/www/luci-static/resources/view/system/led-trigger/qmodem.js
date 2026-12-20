'use strict';
'require baseclass';
'require form';

return baseclass.extend({
	trigger: _('Cellular signal strength (service: qmodem-led)'),
	description: _('Drives the C2000-MAX signal LEDs from QModem RSRQ and SIM state.'),
	kernel: false,
	addFormOptions(s) {
		let o;

		o = s.option(form.ListValue, 'role', _('Role'));
		o.value('signal', _('Signal strength'));
		o.default = 'signal';
		o.rmempty = false;
		o.modalonly = true;
		o.depends('trigger', 'qmodem');

		o = s.option(form.ListValue, 'level', _('Signal level'));
		o.value('1', _('Strong (blue)'));
		o.value('2', _('Medium (green)'));
		o.value('3', _('Weak (red)'));
		o.value('0', _('No signal / no SIM'));
		o.default = '1';
		o.rmempty = false;
		o.description = _('RSRQ >= -12 dB: strong; >= -19 dB: medium; otherwise weak; no SIM or invalid RSRQ: no signal.');
		o.modalonly = true;
		o.depends('trigger', 'qmodem');
	}
});
