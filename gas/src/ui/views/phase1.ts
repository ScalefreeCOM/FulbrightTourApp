import { h, registerView } from '../lib';

registerView({
  id: 'phase1', title: '1 · Host outreach', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
