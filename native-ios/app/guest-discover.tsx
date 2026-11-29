import { Redirect, useLocalSearchParams, useRouter } from "expo-router";
import { Linking, Platform, ScrollView, StyleSheet, View } from "react-native";
import { useT } from "@/src/i18n";
import { guestLocale, guestWebEnabled } from "@/src/guestChat";
import { guestDiscovery, GUEST_POST_SOURCE, GUEST_VIDEO_ID, GUEST_VIDEO_URL, type GuestTopic } from "@/src/guestDiscovery";
import { HomeVideoThumbnail } from "@/src/uiuxfinal/HomeVideoThumbnail";
import { FinalSurface, FinalText } from "@/src/uiuxfinal/Primitives";
import { SettingsButton, SettingsRow } from "@/src/uiuxfinal/Settings";

export default function GuestDiscover() {
  const router = useRouter();
  const { guestView } = useLocalSearchParams<{guestView?: string}>();
  const { locale } = useT();
  const t = guestDiscovery[guestLocale(locale)];
  if (Platform.OS !== "web" || !guestWebEnabled) return <Redirect href="/welcome" />;
  const open = (name: GuestTopic | "notifications") => router.push({pathname:"/guest-discover",params:{guestView:name}});
  const topic = guestView === "tantrums" ? "tantrums" : "reading";
  const video = topic === "tantrums";
  return <ScrollView contentContainerStyle={s.page} testID="guest-discover">
    {guestView === "profile" ? <FinalSurface contentStyle={s.card}>
      <FinalText size={21}>{t.profile}</FinalText>
      <SettingsRow label={t.notifications} onPress={() => open("notifications")} testID="guest-open-notifications" />
      <SettingsButton label={t.signIn} onPress={() => router.push("/login")} />
      <SettingsButton label={t.register} secondary onPress={() => router.push("/register")} />
    </FinalSurface> : guestView === "notifications" ? <FinalSurface contentStyle={s.card}>
      <FinalText secondary>{t.notificationsBody}</FinalText>
      <SettingsRow label={t.reading} onPress={() => open("reading")} testID="guest-notification-post" />
      <SettingsRow label={t.tantrums} onPress={() => open("tantrums")} testID="guest-notification-video" />
    </FinalSurface> : <>
      <FinalSurface contentStyle={s.card} testID={video?"guest-video-detail":"guest-post-detail"}>
        <FinalText size={22}>{video?t.tantrums:t.reading}</FinalText>
        <FinalText size={13} secondary>{t.publicNote}</FinalText>
        {video ? <View style={{flexDirection:"row",alignItems:"center",gap:12}}>
          <HomeVideoThumbnail videoId={GUEST_VIDEO_ID} />
          <FinalText secondary style={{flex:1}}>{t.videoIntro}</FinalText>
        </View> : t.tips.map((tip,index) => <FinalText key={tip} style={{lineHeight:25}}>{index+1}. {tip}</FinalText>)}
        <FinalText size={13} secondary>{video?t.videoSource:t.readSource}</FinalText>
        <SettingsButton label={video?t.watch:t.source} secondary
          onPress={() => void Linking.openURL(video?GUEST_VIDEO_URL:GUEST_POST_SOURCE).catch(() => {})} testID="guest-discovery-source" />
      </FinalSurface>
      <SettingsButton label={t.discuss} onPress={() => router.push({pathname:"/guest-chat",params:{topic}})} testID="guest-discuss-recommendation" />
    </>}
  </ScrollView>;
}

const s = StyleSheet.create({
  page:{width:"100%",maxWidth:740,alignSelf:"center",paddingHorizontal:20,paddingTop:14,paddingBottom:32,gap:16},
  card:{gap:14,padding:20},
});
