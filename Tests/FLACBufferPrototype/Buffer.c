// Throwaway benchmark prototype: not connected to the Timefold app.
#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libavutil/samplefmt.h>
#include <stdlib.h>
#include <stdint.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
typedef struct Slab { uint8_t *data; size_t used,live,capacity; } Slab;
typedef struct Packet { Slab *slab; uint32_t offset,length; } Packet;
typedef struct {
 int kind, block, fill; int64_t frames, cap; int16_t *pcm; AVCodecContext *enc,*dec; AVFrame *frame,*decoded; Packet *packets; Slab *tail; int count,allocated, cursor, head; int64_t readpos; float *l,*r,*m;
} Buffer;
static int die(const char*s,int err){fprintf(stderr,"%s: %d\n",s,err);return err<0?err:-1;}
void *tf_create(int kind,int minutes){Buffer*b=calloc(1,sizeof(*b));b->kind=kind;b->cap=(int64_t)minutes*60*48000;
 if(!kind){b->block=1152;b->pcm=malloc((size_t)b->cap*3*sizeof(int16_t));if(!b->pcm)return NULL;}
 else {const AVCodec*c=avcodec_find_encoder(AV_CODEC_ID_FLAC);if(!c)return NULL;b->enc=avcodec_alloc_context3(c);b->enc->sample_rate=48000;b->enc->sample_fmt=AV_SAMPLE_FMT_S16;b->enc->compression_level=0;av_channel_layout_from_string(&b->enc->ch_layout,"3.0");int e=avcodec_open2(b->enc,c,NULL);if(e<0){die("encoder open",e);return NULL;}b->block=b->enc->frame_size;b->allocated=(int)(b->cap/b->block);if(b->cap%b->block) return NULL;b->packets=calloc(b->allocated,sizeof(*b->packets));b->frame=av_frame_alloc();b->frame->format=b->enc->sample_fmt;b->frame->nb_samples=b->block;b->frame->sample_rate=48000;av_channel_layout_copy(&b->frame->ch_layout,&b->enc->ch_layout);if(av_frame_get_buffer(b->frame,0)<0)return NULL;}
 b->l=malloc(b->block*sizeof(float));b->r=malloc(b->block*sizeof(float));b->m=malloc(b->block*sizeof(float));return b;}
static int16_t quant(float x){x=fmaxf(-1.f,fminf(.9999694824f,x));return (int16_t)lrintf(x*32768.f);}
static int encframe(Buffer*b){int e=avcodec_send_frame(b->enc,b->frame);if(e<0)return die("send frame",e);for(;;){AVPacket*p=av_packet_alloc();e=avcodec_receive_packet(b->enc,p);if(e==AVERROR(EAGAIN)||e==AVERROR_EOF){av_packet_free(&p);break;}if(e<0)return die("receive packet",e);if(b->count==b->allocated){Packet *old=&b->packets[b->head];Slab *slab=old->slab;if(!--slab->live && slab!=b->tail){free(slab->data);free(slab);}b->head=(b->head+1)%b->allocated;b->count--;}
 if(!b->tail || b->tail->capacity-b->tail->used<(size_t)p->size){if(b->tail && !b->tail->live){free(b->tail->data);free(b->tail);}b->tail=calloc(1,sizeof(Slab));b->tail->capacity=p->size>65536?(size_t)p->size:65536;b->tail->data=malloc(b->tail->capacity);}
 Packet *dst=&b->packets[(b->head+b->count)%b->allocated];dst->slab=b->tail;dst->offset=(uint32_t)b->tail->used;dst->length=(uint32_t)p->size;memcpy(b->tail->data+b->tail->used,p->data,p->size);b->tail->used+=p->size;b->tail->live++;b->count++;av_packet_free(&p);}return 0;}
int tf_append(void*ptr,const float*l,const float*r,const float*m,int n){Buffer*b=ptr;for(int i=0;i<n;i++){int16_t *d=b->kind?(int16_t*)b->frame->data[0]+3*b->fill:b->pcm+3*(b->frames%b->cap);d[0]=quant(l[i]);d[1]=quant(r[i]);d[2]=quant(m[i]);b->frames++;if(b->kind&&++b->fill==b->block){int e=encframe(b);if(e<0)return e;b->fill=0;}}return 0;}
long long tf_bytes(void*ptr){Buffer*b=ptr;if(!b->kind)return (b->frames<b->cap?b->frames:b->cap)*6;long long n=0;for(int i=0;i<b->count;i++)n+=b->packets[(b->head+i)%b->allocated].length;return n;}
long long tf_framecount(void*ptr){Buffer*b=ptr;return b->frames<b->cap?b->frames:b->cap;}
int tf_begin(void*ptr){Buffer*b=ptr;b->cursor=0;b->readpos=0;if(!b->kind)return 0;av_frame_free(&b->decoded);avcodec_free_context(&b->dec);if(b->fill)return die("partial frame, benchmark fixture must align",-1);const AVCodec*c=avcodec_find_decoder(AV_CODEC_ID_FLAC);b->dec=avcodec_alloc_context3(c);b->dec->extradata=av_mallocz(b->enc->extradata_size+AV_INPUT_BUFFER_PADDING_SIZE);memcpy(b->dec->extradata,b->enc->extradata,b->enc->extradata_size);b->dec->extradata_size=b->enc->extradata_size;int e=avcodec_open2(b->dec,c,NULL);if(e<0)return die("decoder open",e);b->decoded=av_frame_alloc();return 0;}
int tf_read(void*ptr,const float **l,const float **r,const float **m){Buffer*b=ptr;int n;const int16_t*s;if(!b->kind){int64_t kept=b->frames<b->cap?b->frames:b->cap;if(b->readpos>=kept)return 0;int64_t start=(b->frames> b->cap ? b->frames%b->cap : 0);int64_t at=(start+b->readpos)%b->cap;n=(int)fmin(fmin(b->block,kept-b->readpos),b->cap-at);s=b->pcm+3*at;}else{if(b->cursor>=b->count)return 0;Packet*item=&b->packets[(b->head+b->cursor++)%b->allocated];AVPacket *packet=av_packet_alloc();int e=av_new_packet(packet,item->length);if(e<0)return die("decoder packet",e);memcpy(packet->data,item->slab->data+item->offset,item->length);e=avcodec_send_packet(b->dec,packet);av_packet_free(&packet);if(e<0)return die("decoder send",e);e=avcodec_receive_frame(b->dec,b->decoded);if(e<0)return die("decoder receive",e);if(b->decoded->format!=AV_SAMPLE_FMT_S16)return die("unexpected decoder format",b->decoded->format);n=b->decoded->nb_samples;s=(int16_t*)b->decoded->data[0];}if(n>b->block)return die("oversize output",-1);for(int i=0;i<n;i++){b->l[i]=s[3*i]/32768.f;b->r[i]=s[3*i+1]/32768.f;b->m[i]=s[3*i+2]/32768.f;}b->readpos+=n;*l=b->l;*r=b->r;*m=b->m;return n;}
void tf_destroy(void*ptr){Buffer*b=ptr;if(!b)return;free(b->pcm);for(int i=0;i<b->count;i++){Slab*slab=b->packets[(b->head+i)%b->allocated].slab;if(!--slab->live&&slab!=b->tail){free(slab->data);free(slab);}}if(b->tail){free(b->tail->data);free(b->tail);}free(b->packets);av_frame_free(&b->frame);av_frame_free(&b->decoded);avcodec_free_context(&b->enc);avcodec_free_context(&b->dec);free(b->l);free(b->r);free(b->m);free(b);}
