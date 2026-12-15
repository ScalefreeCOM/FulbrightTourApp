import { desktopNote, registerView } from '../lib';
import { checklistCard } from '../checklist';
import { feedbackFormCard } from '../feedbackCards';

registerView({
  id: 'phase4', title: '4 · Submissions & logistics', group: 'Tour',
  async render(root) {
    root.appendChild(desktopNote("Filling and sending the hosts' attendee forms (Excel) is not available in the web app.", 'phase4'));
    root.appendChild(await feedbackFormCard());
    root.appendChild(await checklistCard(4));
  },
});
