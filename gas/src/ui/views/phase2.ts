import { h, registerView } from '../lib';

registerView({
  id: 'phase2', title: '2 · Program & promotion', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
