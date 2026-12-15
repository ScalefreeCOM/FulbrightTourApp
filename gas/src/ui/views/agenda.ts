import { h, registerView } from '../lib';

registerView({
  id: 'agenda', title: 'Agenda', group: 'Tour',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
