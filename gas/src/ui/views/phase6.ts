import { h, registerView } from '../lib';

registerView({
  id: 'phase6', title: '6 · Wrap-up', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
