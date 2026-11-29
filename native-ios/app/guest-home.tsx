import { Redirect, useRouter } from "expo-router";
import { Platform, Pressable } from "react-native";
import { useT } from "@/src/i18n";
import { guestLocale, guestWebEnabled } from "@/src/guestChat";
import { guestDiscovery, GUEST_VIDEO_ID } from "@/src/guestDiscovery";
import { HomeSurface } from "@/src/uiuxfinal/HomeSurface";
import { UserAvatar } from "@/src/uiuxfinal/UserAvatar";
import { FinalSurface, FinalText } from "@/src/uiuxfinal/Primitives";
import { useNuriTheme } from "@/src/uiux48/Theme";

export default function GuestHome() {
  const router = useRouter();
  const { locale } = useT();
  const { mode } = useNuriTheme();
  const copy = guestDiscovery[guestLocale(locale)];
  if (Platform.OS !== "web" || !guestWebEnabled) return <Redirect href="/welcome" />;
  const open = (guestView: "reading" | "tantrums" | "profile" | "notifications") => router.push({pathname:"/guest-discover",params:{guestView}});
  return <HomeSurface welcome={copy.welcome}
    greeting={mode === "Morning" ? copy.morning : mode === "Afternoon" ? copy.afternoon : copy.evening}
    profile={<Pressable onPress={() => open("profile")} accessibilityRole="button" accessibilityLabel={copy.profile}
      testID="home-settings" style={{width:44,height:44,alignItems:"center",justifyContent:"center"}}><UserAvatar displayName="Guest" /></Pressable>}
    postTitle={copy.reading} postSource={copy.featured} postTestID="home-daily-post-card" onPost={() => open("reading")}
    videoTitle={copy.tantrums} videoSource={copy.featured} videoLabel={copy.videoLabel} videoId={GUEST_VIDEO_ID}
    videoTestID="home-daily-video-card" onVideo={() => open("tantrums")}
    recommendationTail={<Pressable accessibilityRole="button" testID="home-guest-notifications" onPress={() => open("notifications")}>
      <FinalSurface style={{width:330}} contentStyle={{height:112,paddingHorizontal:20,paddingVertical:20,justifyContent:"space-between"}}>
        <FinalText size={18}>{copy.notifications}</FinalText>
        <FinalText size={13} secondary numberOfLines={2}>{copy.notificationsBody}</FinalText>
      </FinalSurface>
    </Pressable>}
    memo={copy.memo} chatLabel={copy.chat} onChat={() => router.push("/guest-chat")} />;
}
