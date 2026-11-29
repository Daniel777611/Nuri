import { Redirect } from "expo-router";
import { Platform } from "react-native";
import { guestWebEnabled } from "@/src/guestChat";

// Preserve old links without exposing a Community preview on the public web.
export default function GuestCommunityRedirect() {
  return <Redirect href={Platform.OS === "web" && guestWebEnabled ? "/guest-home" : "/welcome"} />;
}
