import { h, registerView } from '../lib';

registerView({
  id: 'inbox', title: 'Inbox', group: 'Tools',
  render(root) { root.appendChild(h('p', { class: 'muted' }, 'Not built yet.')); },
});
