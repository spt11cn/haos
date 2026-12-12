/* Sidebar "Supervisor" entry: go straight to the built-in iframe panel,
 * exactly like Waxgourd HAOS does with /api/supervisor_panel/redirect.js.
 * The panel itself is `hassio-main` (embed_iframe) -> /api/hassio/app/entrypoint.js.
 */
class SupervisorEntry extends HTMLElement {
  connectedCallback() {
    window.history.pushState({}, "", "/hassio/system");
    window.dispatchEvent(new Event("location-changed"));
  }
}

customElements.define("supervisor-entry", SupervisorEntry);
