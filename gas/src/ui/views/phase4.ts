import { h, registerView } from '../lib';

registerView({
  id: 'phase4', title: '4 · Submissions & logistics', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
