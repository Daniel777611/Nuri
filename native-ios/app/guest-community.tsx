import { useState } from "react";
import { Redirect, useRouter } from "expo-router";
import { Platform, ScrollView, StyleSheet, View } from "react-native";
import { Image } from "expo-image";
import { useT } from "@/src/i18n";
import { guestLocale, guestWebEnabled } from "@/src/guestChat";
import { guestDiscovery } from "@/src/guestDiscovery";
import { ChoiceChip } from "@/src/uiux48/Primitives";
import { FinalSurface, FinalText } from "@/src/uiuxfinal/Primitives";
import { SettingsButton } from "@/src/uiuxfinal/Settings";

export default function GuestCommunity() {
  const router = useRouter();
  const { locale } = useT();
  const t = guestDiscovery[guestLocale(locale)];
  const [friends, setFriends] = useState(false);
  const [expanded, setExpanded] = useState(false);
  if (Platform.OS !== "web" || !guestWebEnabled) return <Redirect href="/welcome" />;
  const signIn = () => router.push({pathname:"/guest-discover",params:{guestView:"profile"}});
  return <ScrollView contentContainerStyle={s.page} testID="guest-community">
    <FinalSurface contentStyle={s.card}>
      <FinalText secondary size={13}>{t.preview}</FinalText>
      <View style={s.choices}>
        <ChoiceChip label={t.questions} selected={!friends} onPress={() => setFriends(false)} testID="guest-community-bottles" />
        <ChoiceChip label={t.friends} selected={friends} onPress={() => setFriends(true)} testID="guest-community-friends" />
      </View>
      <Image source={friends?require("@/assets/final-flow-20261101/parent-friends.png"):require("@/assets/final-flow-20261101/question-mascot.svg")}
        style={s.art} contentFit="contain" accessible={false}/>
      <FinalText size={18} style={{textAlign:"center"}}>{friends?t.meet:t.ask}</FinalText>
      <SettingsButton label={friends?t.find:t.post} onPress={signIn} testID="guest-community-account-action"/>
      <FinalText secondary size={13}>{t.accountOnly}</FinalText>
    </FinalSurface>
    <FinalSurface contentStyle={s.card}>
      {friends ? <FinalText>{t.friendSample}</FinalText> : <>
        <SettingsButton label={t.question} secondary onPress={() => setExpanded(v => !v)} testID="guest-community-question"/>
        {expanded ? <><FinalText>{t.answer}</FinalText>
          <SettingsButton label={t.reply} secondary onPress={signIn} /></> : null}
      </>}
    </FinalSurface>
  </ScrollView>;
}

const s = StyleSheet.create({
  page:{width:"100%",maxWidth:610,alignSelf:"center",padding:16,gap:12},
  card:{padding:18,gap:12},
  choices:{flexDirection:"row",flexWrap:"wrap",gap:6},
  art:{width:146,height:157,alignSelf:"center"},
});
