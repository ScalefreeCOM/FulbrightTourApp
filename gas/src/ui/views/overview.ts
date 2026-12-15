import { h, registerView } from '../lib';

registerView({
  id: 'overview', title: 'Overview', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
