import { h, registerView } from '../lib';

registerView({
  id: 'phase3', title: '3 · Registration & data quality', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
