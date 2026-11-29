import type { ReactNode } from "react";
import { Pressable, ScrollView, View } from "react-native";
import { NuriKeyboardFrame } from "@/src/uiux48/Primitives";
import { NuriAvatar } from "@/src/uiux48/Scene";
import { HomeVideoThumbnail } from "./HomeVideoThumbnail";
import { FinalSurface, FinalText } from "./Primitives";

type Props = {
  welcome: string; greeting: string; profile: ReactNode; banner?: ReactNode;
  postTitle: string; postSource: string; onPost: () => void; postTestID: string;
  videoTitle: string; videoLabel: string; videoSource: string; videoId?: string;
  onVideo: () => void; videoTestID: string;
  recommendationTail?: ReactNode;
  memo: string; chatLabel: string; onChat: () => void; children?: ReactNode;
};

/** The actual App home, independent of whether its content is account-owned or public preview data. */
export function HomeSurface(p: Props) {
  return <View style={{flex:1,minHeight:0}} testID="home-screen">
    <View style={{height:60,paddingLeft:16,paddingRight:32,flexDirection:"row",alignItems:"center",gap:10}}>
      <NuriAvatar /><FinalText size={20} secondary style={{lineHeight:28,fontWeight:"500",flex:1}}>{p.welcome}</FinalText>
      {p.profile}
    </View>
    {p.banner}
    <NuriKeyboardFrame>
      <View style={{flex:1,minHeight:0}}>
        <View style={{height:156}}>
          <ScrollView horizontal showsHorizontalScrollIndicator={false} snapToInterval={342} decelerationRate="fast" contentContainerStyle={{paddingLeft:24,paddingRight:24,paddingTop:15,paddingBottom:22,gap:12}} testID="home-recommendations">
            <Pressable onPress={p.onPost} accessibilityRole="button" testID={p.postTestID}>
              <FinalSurface style={{width:330}} contentStyle={{height:112,paddingHorizontal:20,paddingTop:33,paddingBottom:20,justifyContent:"space-between"}}>
                <FinalText size={18} numberOfLines={1} style={{fontWeight:"500",lineHeight:26}}>{p.postTitle}</FinalText>
                <FinalText size={12} secondary numberOfLines={1} style={{fontWeight:"500"}} testID="home-daily-post-source-line">{p.postSource}</FinalText>
              </FinalSurface>
            </Pressable>
            <Pressable onPress={p.onVideo} accessibilityRole="button" testID={p.videoTestID}>
              <FinalSurface surfaceColor="rgba(235,223,216,.75)" style={{width:330}} contentStyle={{height:112,paddingLeft:12,paddingRight:20,paddingVertical:16,flexDirection:"row",gap:12}}>
                <HomeVideoThumbnail videoId={p.videoId}/>
                <View style={{flex:1,minWidth:0,marginTop:-2,gap:6}}>
                  <FinalText size={12} style={{fontWeight:"500"}}>{p.videoLabel}</FinalText>
                  <FinalText size={18} numberOfLines={1} style={{lineHeight:26,fontWeight:"500"}} testID="home-daily-video-external-title">{p.videoTitle}</FinalText>
                  <FinalText size={12} style={{fontWeight:"500"}}>{p.videoSource}</FinalText>
                </View>
              </FinalSurface>
            </Pressable>
            {p.recommendationTail}
          </ScrollView>
        </View>
        <Pressable accessibilityRole="button" accessibilityLabel={p.chatLabel} onPress={p.onChat} style={{position:"absolute",left:24,right:24,bottom:9}} testID="home-nuri-action">
          <FinalSurface bordered contentStyle={{minHeight:169,paddingHorizontal:20,paddingTop:16,paddingBottom:46,gap:7}} testID="home-inline-chat-card">
            <View style={{height:44,justifyContent:"center"}}><FinalText size={14} secondary style={{lineHeight:26,fontWeight:"500"}}>{p.greeting}</FinalText></View>
            <FinalText size={18} numberOfLines={2} style={{lineHeight:28,fontWeight:"500"}} testID="home-nuri-memo">{p.memo}</FinalText>
          </FinalSurface>
        </Pressable>
      </View>
    </NuriKeyboardFrame>
    {p.children}
  </View>;
}
