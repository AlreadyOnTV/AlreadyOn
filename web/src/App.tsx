// Server navigation, including Dashboard, remains owner-only.
import { useState } from "react";
import { Navigate, Route, Routes } from "react-router-dom";
import GuidePage from "./pages/GuidePage";
import AdminPage from "./pages/AdminPage";
import ProfileSettingsPage from "./pages/ProfileSettingsPage";
import AdminSettingsPage from "./pages/AdminSettingsPage";
import { useUsers } from "./users/UsersContext";

function App() {
  const { currentUserId } = useUsers();
  // A plain dismissal lasts through guide navigation but ends on page reload.
  const [dismissedUpdateId, setDismissedUpdateId] = useState<string | null>(null);
  return (
    <Routes>
      <Route path="/" element={<GuidePage key={currentUserId} dismissedUpdateId={dismissedUpdateId} onDismissUpdate={setDismissedUpdateId} />} />
      <Route path="/profile" element={<ProfileSettingsPage key={currentUserId} />} />
      <Route path="/account" element={<AdminSettingsPage />} />
      <Route path="/dashboard" element={<Navigate to="/admin/dashboard" replace />} />
      <Route path="/admin" element={<Navigate to="/admin/dashboard" replace />} />
      <Route path="/admin/:tab" element={<AdminPage />} />
      <Route path="*" element={<Navigate to="/" replace />} />
    </Routes>
  );
}

export default App;
