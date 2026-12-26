// Videos hosted on GitHub. github.com shows a player for a link to one that is a
// paragraph of its own. Here nothing is asked from the network before the reader
// clicks: the control is all there is, with the link beside it.

const UUID = '[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}';
const VIDEO_LINK = new RegExp('^https://(?:github\\.com/(?:user-attachments/assets'
  + `|[\\w.-]+/[\\w.-]+/assets/\\d+)/${UUID}|user-images\\.githubusercontent\\.com/\\d+/[\\w-]+)(?:\\.(?:mp4|mov|webm))?$`, 'i');

/** Whether github.com could show this address as a video. Without an ending it can be any file. */
export const isVideoLink = (url) => VIDEO_LINK.test(url);

/** The address that a video block shows. An unclosed link before the block can put another one into it. */
export const videoURL = (block) => [...block.querySelectorAll('a[href]')]
  .map((link) => link.getAttribute('href')).find((url, i) => url === block.querySelectorAll('a[href]')[i].textContent) ?? '';

/** Puts a player in place of the control. What is no video gets the control back, with a note. */
export function loadVideo(block, button, say) {
  const url = videoURL(block);
  if (!isVideoLink(url)) return;
  block.querySelector('.mdv-video-note')?.remove();
  const video = document.createElement('video');
  video.controls = true;
  video.playsInline = true;
  video.preload = 'metadata';
  video.tabIndex = 0;
  video.setAttribute('aria-label', 'Video');
  video.addEventListener('error', () => {
    if (!block.contains(video)) return;
    const hadFocus = document.activeElement === video;
    const note = document.createElement('span');
    note.className = 'mdv-video-note';
    note.textContent = 'This could not be loaded as a video.';
    video.replaceWith(button);
    block.append(note);
    say(note.textContent);
    if (hadFocus) button.focus({ preventScroll: true });
  });
  button.replaceWith(video);
  video.src = url;
  video.focus({ preventScroll: true });
}
