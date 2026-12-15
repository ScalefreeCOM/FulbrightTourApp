import { h, registerView } from '../lib';

registerView({
  id: 'phase5', title: '5 · Tour days', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
