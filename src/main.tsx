import { createRoot } from "react-dom/client";
import { registerSW } from "virtual:pwa-register";
import App from "./App.tsx";
import "./index.css";

// Mantém o app instalado (PWA) sempre na versão mais nova:
// quando sai um deploy novo, o service worker é trocado e a página recarrega sozinha.
registerSW({
  immediate: true,
  onRegisteredSW(_url, registration) {
    if (!registration) return;
    const checkForUpdate = () => registration.update().catch(() => {});
    // Verifica ao voltar para o app e a cada 30 minutos
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible") checkForUpdate();
    });
    setInterval(checkForUpdate, 30 * 60 * 1000);
  },
});

createRoot(document.getElementById("root")!).render(<App />);
