import { h, registerView } from '../lib';

registerView({
  id: 'phase0', title: '0 · Setup', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
