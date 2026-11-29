import { Redirect } from "expo-router";

// Public web only exposes production-ready features. Do not mount or import
// the native Community screen when a user opens a saved Community link.
export default function CommunityWeb() {
  return <Redirect href="/(tabs)" />;
}
